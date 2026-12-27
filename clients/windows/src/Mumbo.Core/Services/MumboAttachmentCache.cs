using System.Diagnostics.CodeAnalysis;
using System.Net;
using System.Security.Cryptography;
using System.Text;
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
/// Per-attachment <c>.original</c> eager download lifecycle state
/// (mirrors Apple <c>MumboOriginalDownloadState</c> in <c>docs/ui-reference/imessage-chat/</c> §6).
/// </summary>
public enum OriginalDownloadStatus
{
    Idle,
    Downloading,
    Ready,
    Failed,
    Expired,
}

/// <summary>
/// Immutable snapshot of an attachment's <c>.original</c> download state.
/// </summary>
public sealed record OriginalDownloadState(
    OriginalDownloadStatus Status,
    string? LocalPath = null,
    string? ErrorMessage = null)
{
    public static OriginalDownloadState Idle { get; } = new(OriginalDownloadStatus.Idle);

    public static OriginalDownloadState Downloading { get; } = new(OriginalDownloadStatus.Downloading);

    public static OriginalDownloadState Expired { get; } = new(OriginalDownloadStatus.Expired);

    public static OriginalDownloadState Ready(string localPath) =>
        new(OriginalDownloadStatus.Ready, LocalPath: localPath);

    public static OriginalDownloadState Failed(string errorMessage) =>
        new(OriginalDownloadStatus.Failed, ErrorMessage: errorMessage);

    public bool IsIdle => Status == OriginalDownloadStatus.Idle;

    public bool IsDownloading => Status == OriginalDownloadStatus.Downloading;

    public bool IsReady => Status == OriginalDownloadStatus.Ready && !string.IsNullOrEmpty(LocalPath);

    public bool IsFailed => Status == OriginalDownloadStatus.Failed;

    public bool IsExpired => Status == OriginalDownloadStatus.Expired;

    public bool CanOpenQuickLook => IsReady;
}

/// <summary>
/// Event payload emitted strictly outside cache locks whenever an attachment's
/// <c>.original</c> download state changes.
/// </summary>
public sealed class OriginalDownloadStateChangedEventArgs(
    string attachmentId,
    OriginalDownloadState state) : EventArgs
{
    public string AttachmentId { get; } = attachmentId;

    public OriginalDownloadState State { get; } = state;
}

/// <summary>
/// Pure, offline-testable policy governing click/tap and Spacebar Quick Look opening.
/// </summary>
public enum QuickLookOpenGateDecision
{
    Allowed,
    BlockedDownloading,
    BlockedNotReady,
    RetryRequired,
    BlockedExpired,
}

/// <summary>
/// Evaluates whether a Quick Look viewer may open immediately for a given
/// <see cref="OriginalDownloadState"/>.
/// </summary>
public static class QuickLookOpenGate
{
    public static QuickLookOpenGateDecision Evaluate(OriginalDownloadState state)
    {
        ArgumentNullException.ThrowIfNull(state);
        return state.Status switch
        {
            OriginalDownloadStatus.Ready when !string.IsNullOrEmpty(state.LocalPath) =>
                QuickLookOpenGateDecision.Allowed,
            OriginalDownloadStatus.Downloading => QuickLookOpenGateDecision.BlockedDownloading,
            OriginalDownloadStatus.Failed => QuickLookOpenGateDecision.RetryRequired,
            OriginalDownloadStatus.Expired => QuickLookOpenGateDecision.BlockedExpired,
            _ => QuickLookOpenGateDecision.BlockedNotReady,
        };
    }
}

/// <summary>
/// Thread-safe bounded in-memory LRU cache + bounded <c>0700</c>/<c>0600</c> temp-disk LRU cache
/// and eager <c>.original</c> background download queue keyed strictly by
/// <c>(serverUrl, identity, attachmentId, variant)</c>.
///
/// Guarantees:
/// <list type="bullet">
/// <item>Never includes bearer tokens in keys or logs raw URLs, tokens, or file paths.</item>
/// <item>Bounded eager download concurrency (default 4) with per-<c>attachmentId</c> deduplication.</item>
/// <item>Unhover (<see cref="CancelPrefetch"/>) never cancels eager <c>.original</c> downloads.</item>
/// <item>Epoch + monotonic <c>trackerToken</c> identity guard prevents stale downloads from clobbering
/// newer epochs or deleting newer files for the same <c>attachmentId</c>.</item>
/// <item>Single-owner <see cref="CancellationTokenSource"/> disposal via ref-counted scope holders.</item>
/// <item>State observers are notified strictly outside locks (including on queued disk-cache hits).</item>
/// </list>
/// </summary>
public sealed class MumboAttachmentCache : IDisposable
{
    public const string DiskDirectoryPrefix = "mumbo-ql-prefetch-";
    public const long DefaultMaxTotalBytes = 32L * 1024L * 1024L;
    public const int DefaultMaxEntries = 256;
    public const long DefaultMaxDiskBytes = 128L * 1024L * 1024L;
    public const int DefaultMaxDiskEntries = 128;
    public const int DefaultMaxConcurrentEagerDownloads = 4;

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

    private sealed class DiskEntry
    {
        public required CacheKey Key { get; init; }
        public required string FilePath { get; init; }
        public required string MimeType { get; init; }
        public required long ByteCount { get; init; }
        public required LinkedListNode<CacheKey> LruNode { get; init; }
    }

    /// <summary>
    /// Ref-counted <see cref="CancellationTokenSource"/> holder ensuring a CTS is never disposed
    /// while any async worker can still read its <see cref="CancellationToken"/>.
    /// </summary>
    private sealed class ScopeTokenHolder
    {
        private readonly CancellationTokenSource _cts = new();
        private int _refCount = 1; // 1 owned by MumboAttachmentCache._scopeHolder

        public CancellationToken Token => _cts.Token;

        public void AddRef()
        {
            while (true)
            {
                int current = Volatile.Read(ref _refCount);
                if (current <= 0)
                {
                    return;
                }

                if (Interlocked.CompareExchange(ref _refCount, current + 1, current) == current)
                {
                    return;
                }
            }
        }

        public void CancelAndRelease()
        {
            try
            {
                _cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
            }

            Release();
        }

        public void Release()
        {
            if (Interlocked.Decrement(ref _refCount) == 0)
            {
                _cts.Dispose();
            }
        }
    }

    private sealed class InFlightPrefetch
    {
        public required ulong Epoch { get; init; }
        public required long RequestToken { get; init; }
        public required Task<byte[]?> Task { get; init; }
        public required ScopeTokenHolder ScopeHolder { get; init; }
        public CancellationTokenSource? HoverCts { get; init; }
        public bool IsEager { get; set; }
    }

    private sealed class EagerQueueItem
    {
        public required CacheKey Key { get; init; }
        public required Func<string, CancellationToken, Task<byte[]>> Loader { get; init; }
        public required string? MimeType { get; init; }
        public required ulong Epoch { get; init; }
    }

    private sealed class ActiveEagerEntry
    {
        public required long TrackerToken { get; init; }
        public required ulong Epoch { get; init; }
    }

    private sealed class ObserverSubscription(
        MumboAttachmentCache owner,
        long id) : IDisposable
    {
        private int _disposed;

        public void Dispose()
        {
            if (Interlocked.Exchange(ref _disposed, 1) == 0)
            {
                owner.RemoveObserver(id);
            }
        }
    }

    private readonly object _sync = new();
    private readonly Dictionary<CacheKey, CacheNode> _entries = new();
    private readonly Dictionary<CacheKey, (int Width, int Height)> _dimensions = new();
    private readonly Dictionary<CacheKey, InFlightPrefetch> _inflightPrefetches = new();
    private readonly LinkedList<CacheKey> _lruOrder = new();

    private readonly string _diskBaseDirectory;
    private readonly string _diskSubdirectoryName;
    private readonly Dictionary<CacheKey, DiskEntry> _diskEntries = new();
    private readonly LinkedList<CacheKey> _diskLruOrder = new();
    private string? _diskDirectory;
    private long _diskTotalBytes;

    private readonly Dictionary<string, OriginalDownloadState> _originalStates = new(StringComparer.Ordinal);
    private readonly LinkedList<EagerQueueItem> _eagerQueue = new();
    private readonly HashSet<string> _queuedEagerIds = new(StringComparer.Ordinal);
    private readonly Dictionary<string, ActiveEagerEntry> _activeEager = new(StringComparer.Ordinal);
    private readonly Dictionary<long, Action<string, OriginalDownloadState>> _stateObservers = new();

    private ScopeTokenHolder _scopeHolder = new();
    private ulong _epoch;
    private long _nextTrackerToken;
    private long _nextObserverId;
    private long _totalBytes;
    private int _disposed;

    public MumboAttachmentCache(
        long maxTotalBytes = DefaultMaxTotalBytes,
        int maxEntries = DefaultMaxEntries,
        long maxDiskBytes = DefaultMaxDiskBytes,
        int maxDiskEntries = DefaultMaxDiskEntries,
        int maxConcurrentEagerDownloads = DefaultMaxConcurrentEagerDownloads,
        string? diskCacheBaseDirectory = null)
    {
        if (maxTotalBytes <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxTotalBytes), "Maximum cache bytes must be positive.");
        }

        if (maxEntries <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxEntries), "Maximum cache entry count must be positive.");
        }

        if (maxDiskBytes <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxDiskBytes), "Maximum disk cache bytes must be positive.");
        }

        if (maxDiskEntries <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxDiskEntries), "Maximum disk cache entry count must be positive.");
        }

        if (maxConcurrentEagerDownloads <= 0)
        {
            throw new ArgumentOutOfRangeException(
                nameof(maxConcurrentEagerDownloads),
                "Maximum concurrent eager downloads must be positive.");
        }

        MaxTotalBytes = maxTotalBytes;
        MaxEntries = maxEntries;
        MaxDiskBytes = maxDiskBytes;
        MaxDiskEntries = maxDiskEntries;
        MaxConcurrentEagerDownloads = maxConcurrentEagerDownloads;

        _diskBaseDirectory = Path.GetFullPath(
            string.IsNullOrWhiteSpace(diskCacheBaseDirectory)
                ? Path.GetTempPath()
                : diskCacheBaseDirectory);
        _diskSubdirectoryName = $"{DiskDirectoryPrefix}{Guid.NewGuid():N}";
    }

    public event EventHandler<OriginalDownloadStateChangedEventArgs>? OriginalDownloadStateChanged;

    public long MaxTotalBytes { get; }

    public int MaxEntries { get; }

    public long MaxDiskBytes { get; }

    public int MaxDiskEntries { get; }

    public int MaxConcurrentEagerDownloads { get; }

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

    public int DiskCount
    {
        get
        {
            lock (_sync)
            {
                return _diskEntries.Count;
            }
        }
    }

    public long DiskTotalBytes
    {
        get
        {
            lock (_sync)
            {
                return _diskTotalBytes;
            }
        }
    }

    public string? DiskCacheDirectory
    {
        get
        {
            lock (_sync)
            {
                return _diskDirectory;
            }
        }
    }

    public int EagerActiveCount
    {
        get
        {
            lock (_sync)
            {
                return _activeEager.Count;
            }
        }
    }

    public int EagerQueuedCount
    {
        get
        {
            lock (_sync)
            {
                return _queuedEagerIds.Count;
            }
        }
    }

    public ulong CurrentEpoch
    {
        get
        {
            lock (_sync)
            {
                return _epoch;
            }
        }
    }

    public IDisposable SubscribeOriginalStateChanges(Action<string, OriginalDownloadState> observer)
    {
        ArgumentNullException.ThrowIfNull(observer);
        long id;
        lock (_sync)
        {
            id = ++_nextObserverId;
            _stateObservers[id] = observer;
        }

        return new ObserverSubscription(this, id);
    }

    private void RemoveObserver(long id)
    {
        lock (_sync)
        {
            _stateObservers.Remove(id);
        }
    }

    public bool TryGet(
        string attachmentId,
        AttachmentVariant variant,
        [NotNullWhen(true)] out CachedAttachmentEntry? entry,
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

        if (variant == AttachmentVariant.LiveVideo)
        {
            return;
        }

        string normalizedMime = AttachmentUploadLimits.NormalizeMimeType(mimeType);
        if (!AttachmentUploadLimits.IsAllowedMimeType(normalizedMime, variant))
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
            SetMemoryLocked(key, copy, normalizedMime, trimmedEtag);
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
        List<(string AttachmentId, OriginalDownloadState State)> changesToEmit = [];
        List<string> filesToDelete = [];

        lock (_sync)
        {
            bool removed = false;
            if (_entries.Remove(key, out CacheNode? removedNode))
            {
                _totalBytes -= removedNode.Data.Length;
                _lruOrder.Remove(removedNode.LruNode);
                removed = true;
            }

            if ((variant == AttachmentVariant.Original || variant == AttachmentVariant.LiveVideo)
                && _diskEntries.Remove(key, out DiskEntry? diskRemoved))
            {
                _diskTotalBytes -= diskRemoved.ByteCount;
                _diskLruOrder.Remove(diskRemoved.LruNode);
                filesToDelete.Add(diskRemoved.FilePath);
                if (variant == AttachmentVariant.Original
                    && _originalStates.TryGetValue(attachmentId, out OriginalDownloadState? prevState)
                    && prevState.Status != OriginalDownloadStatus.Expired
                    && _originalStates.Remove(attachmentId))
                {
                    changesToEmit.Add((attachmentId, OriginalDownloadState.Idle));
                }

                removed = true;
            }

            if (!removed)
            {
                return false;
            }
        }

        DeleteFilesBestEffort(filesToDelete);
        NotifyStateObservers(changesToEmit);
        return true;
    }

    /// <summary>
    /// Returns the current <c>.original</c> download state for <paramref name="attachmentId"/>,
    /// validating disk hits against the active <c>0700</c> cache directory and emitting
    /// <see cref="OriginalDownloadState.Idle"/> outside locks if a cached file disappeared.
    /// </summary>
    public OriginalDownloadState GetOriginalDownloadState(
        string attachmentId,
        string serverUrl = "",
        string identity = "")
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return OriginalDownloadState.Idle;
        }

        var key = BuildKey(serverUrl, identity, attachmentId, AttachmentVariant.Original);
        (string AttachmentId, OriginalDownloadState State)? evictedChange = null;
        OriginalDownloadState result;

        lock (_sync)
        {
            if (_originalStates.TryGetValue(attachmentId, out OriginalDownloadState? expiredCheck)
                && expiredCheck.Status == OriginalDownloadStatus.Expired)
            {
                return expiredCheck;
            }

            if (TryValidateDiskHitLocked(key, out DiskEntry? validDisk))
            {
                var ready = OriginalDownloadState.Ready(validDisk.FilePath);
                if (_originalStates.TryGetValue(attachmentId, out OriginalDownloadState? existing) && existing == ready)
                {
                    return ready;
                }

                _originalStates[attachmentId] = ready;
                evictedChange = (attachmentId, ready);
                result = ready;
            }
            else if (_originalStates.TryGetValue(attachmentId, out OriginalDownloadState? existing))
            {
                if (existing.Status == OriginalDownloadStatus.Ready)
                {
                    // File was evicted or removed externally; transition to Idle (never perpetual spinner).
                    _originalStates.Remove(attachmentId);
                    evictedChange = (attachmentId, OriginalDownloadState.Idle);
                    result = OriginalDownloadState.Idle;
                }
                else
                {
                    result = existing;
                }
            }
            else
            {
                result = OriginalDownloadState.Idle;
            }
        }

        if (evictedChange is { } change)
        {
            NotifyStateObservers([change]);
        }

        return result;
    }

    /// <summary>
    /// Returns the validated local file path of a cached <c>.original</c> entry if present on disk
    /// inside the active <c>0700</c> cache directory.
    /// </summary>
    public string? GetCachedOriginalFilePath(
        string attachmentId,
        string serverUrl = "",
        string identity = "")
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return null;
        }

        var key = BuildKey(serverUrl, identity, attachmentId, AttachmentVariant.Original);
        bool becameIdle = false;
        string? resolvedPath = null;

        lock (_sync)
        {
            if (TryValidateDiskHitLocked(key, out DiskEntry? entry))
            {
                _diskLruOrder.Remove(entry.LruNode);
                _diskLruOrder.AddLast(entry.LruNode);
                resolvedPath = entry.FilePath;
            }
            else if (_originalStates.TryGetValue(attachmentId, out OriginalDownloadState? existing)
                && existing.Status == OriginalDownloadStatus.Ready)
            {
                _originalStates.Remove(attachmentId);
                becameIdle = true;
            }
        }

        if (becameIdle)
        {
            NotifyStateObservers([(attachmentId, OriginalDownloadState.Idle)]);
        }

        return resolvedPath;
    }

    /// <summary>
    /// Marks an attachment as terminally <see cref="OriginalDownloadStatus.Expired"/> (<c>HTTP 410 Gone</c>),
    /// evicting stale memory and disk entries across all variants (<c>Thumb</c>, <c>Original</c>, <c>LiveVideo</c>),
    /// canceling any in-flight hover prefetch, and notifying observers strictly outside locks.
    /// </summary>
    public void MarkExpired(
        string attachmentId,
        string serverUrl = "",
        string identity = "")
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return;
        }

        MarkExpiredCore(
            NormalizeServerKey(serverUrl),
            (identity ?? string.Empty).Trim(),
            attachmentId);
    }

    private void MarkExpiredCore(
        string serverKey,
        string trimmedIdentity,
        string attachmentId,
        ulong? expectedEpoch = null,
        long? expectedTrackerToken = null)
    {
        var filesToDelete = new List<string>();
        var hoverCtsToCancel = new List<CancellationTokenSource>();
        var changesToEmit = new List<(string AttachmentId, OriginalDownloadState State)>();
        List<(EagerQueueItem Item, long TrackerToken, ScopeTokenHolder ScopeHolder)> toStart;

        lock (_sync)
        {
            if (expectedEpoch is { } epoch && expectedTrackerToken is { } trackerToken
                && (_epoch != epoch
                    || !_activeEager.TryGetValue(attachmentId, out ActiveEagerEntry? active)
                    || active.Epoch != epoch
                    || active.TrackerToken != trackerToken))
            {
                return;
            }

            AttachmentVariant[] variants =
            [
                AttachmentVariant.Thumb,
                AttachmentVariant.Original,
                AttachmentVariant.LiveVideo,
            ];

            foreach (AttachmentVariant variant in variants)
            {
                var key = new CacheKey(serverKey, trimmedIdentity, attachmentId, variant);
                if (_entries.Remove(key, out CacheNode? memNode))
                {
                    _totalBytes -= memNode.Data.Length;
                    _lruOrder.Remove(memNode.LruNode);
                }

                _dimensions.Remove(key);

                if (_diskEntries.Remove(key, out DiskEntry? diskNode))
                {
                    _diskTotalBytes = Math.Max(0, _diskTotalBytes - diskNode.ByteCount);
                    _diskLruOrder.Remove(diskNode.LruNode);
                    filesToDelete.Add(diskNode.FilePath);
                }

                if (_inflightPrefetches.Remove(key, out InFlightPrefetch? inflight) && inflight.HoverCts is not null)
                {
                    hoverCtsToCancel.Add(inflight.HoverCts);
                }
            }

            if (_queuedEagerIds.Remove(attachmentId))
            {
                LinkedListNode<EagerQueueItem>? node = _eagerQueue.First;
                while (node is not null)
                {
                    LinkedListNode<EagerQueueItem>? next = node.Next;
                    if (string.Equals(node.Value.Key.AttachmentId, attachmentId, StringComparison.Ordinal))
                    {
                        _eagerQueue.Remove(node);
                    }

                    node = next;
                }
            }

            _activeEager.Remove(attachmentId);
            SetOriginalStateLocked(attachmentId, OriginalDownloadState.Expired, changesToEmit);
            toStart = PumpEagerQueueLocked(changesToEmit);
        }

        foreach (CancellationTokenSource cts in hoverCtsToCancel)
        {
            try
            {
                cts.Cancel();
            }
            catch (ObjectDisposedException)
            {
            }
        }

        DeleteFilesBestEffort(filesToDelete);
        NotifyStateObservers(changesToEmit);
        StartEagerWorkers(toStart);
    }

    /// <summary>
    /// Returns the validated local file path of a cached <c>LiveVideo</c> entry if present on disk
    /// inside the active <c>0700</c> cache directory and not marked expired.
    /// </summary>
    public string? GetCachedLiveVideoFilePath(
        string attachmentId,
        string serverUrl = "",
        string identity = "")
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return null;
        }

        var key = BuildKey(serverUrl, identity, attachmentId, AttachmentVariant.LiveVideo);
        lock (_sync)
        {
            if (_originalStates.TryGetValue(attachmentId, out OriginalDownloadState? state)
                && state.Status == OriginalDownloadStatus.Expired)
            {
                return null;
            }

            if (TryValidateDiskHitLocked(key, out DiskEntry? entry))
            {
                _diskLruOrder.Remove(entry.LruNode);
                _diskLruOrder.AddLast(entry.LruNode);
                return entry.FilePath;
            }

            return null;
        }
    }

    /// <summary>
    /// Writes a Live Photo companion video to the bounded <c>0700</c>/<c>0600</c> temp-disk LRU cache
    /// keyed strictly by <c>(serverUrl, identity, attachmentId, AttachmentVariant.LiveVideo)</c>.
    /// Never stores video blobs in the in-memory image cache.
    /// </summary>
    public string? StoreLiveVideoFile(
        string attachmentId,
        byte[] data,
        string? mimeType = null,
        string serverUrl = "",
        string identity = "")
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId)
            || data is null
            || data.Length == 0
            || data.Length > Math.Min(MaxDiskBytes, AttachmentUploadLimits.MaxLiveVideoBytes))
        {
            return null;
        }

        string resolvedMime = ResolveMimeType(mimeType, data);
        if (!AttachmentUploadLimits.IsAllowedLiveVideoMimeType(resolvedMime))
        {
            return null;
        }

        var key = BuildKey(serverUrl, identity, attachmentId, AttachmentVariant.LiveVideo);
        string? filePath;
        List<string> filesToDelete = [];
        var changesToEmit = new List<(string AttachmentId, OriginalDownloadState State)>();

        lock (_sync)
        {
            if (_disposed != 0)
            {
                return null;
            }

            if (_originalStates.TryGetValue(attachmentId, out OriginalDownloadState? state)
                && state.Status == OriginalDownloadStatus.Expired)
            {
                return null;
            }

            string dir = EnsureDiskDirectoryLocked();
            string fileName = BuildSanitizedCacheFileName(key, resolvedMime);
            filePath = Path.GetFullPath(Path.Combine(dir, fileName));
            if (!IsPathInsideDirectory(filePath, dir))
            {
                throw new InvalidOperationException("Rejected live video cache path outside cache directory.");
            }

            if (_diskEntries.Remove(key, out DiskEntry? existingDisk))
            {
                _diskTotalBytes = Math.Max(0, _diskTotalBytes - existingDisk.ByteCount);
                _diskLruOrder.Remove(existingDisk.LruNode);
                if (!string.Equals(existingDisk.FilePath, filePath, StringComparison.Ordinal))
                {
                    TryDeleteFileBestEffort(existingDisk.FilePath);
                }
            }

            WriteFileWithRestrictivePermissions(filePath, data);

            LinkedListNode<CacheKey> lruNode = _diskLruOrder.AddLast(key);
            _diskEntries[key] = new DiskEntry
            {
                Key = key,
                FilePath = filePath,
                MimeType = resolvedMime,
                ByteCount = data.Length,
                LruNode = lruNode,
            };
            _diskTotalBytes += data.Length;

            while ((_diskTotalBytes > MaxDiskBytes || _diskEntries.Count > MaxDiskEntries)
                && _diskLruOrder.First is { } oldest)
            {
                _diskLruOrder.RemoveFirst();
                if (_diskEntries.Remove(oldest.Value, out DiskEntry? evicted))
                {
                    _diskTotalBytes = Math.Max(0, _diskTotalBytes - evicted.ByteCount);
                    filesToDelete.Add(evicted.FilePath);
                    if (evicted.Key.Variant == AttachmentVariant.Original
                        && !string.Equals(evicted.Key.AttachmentId, key.AttachmentId, StringComparison.Ordinal))
                    {
                        SetOriginalStateLocked(evicted.Key.AttachmentId, OriginalDownloadState.Idle, changesToEmit);
                    }
                }
            }

            filePath = _diskEntries.TryGetValue(key, out DiskEntry? stored) ? stored.FilePath : null;
        }

        DeleteFilesBestEffort(filesToDelete);
        NotifyStateObservers(changesToEmit);
        return filePath;
    }

    /// <summary>
    /// Writes <c>.original</c> bytes to the bounded <c>0700</c>/<c>0600</c> temp-disk LRU cache
    /// and emits <see cref="OriginalDownloadState.Ready"/> / LRU <see cref="OriginalDownloadState.Idle"/>
    /// transitions strictly outside locks.
    /// </summary>
    public string? StoreOriginalFile(
        string attachmentId,
        byte[] data,
        string? mimeType = null,
        string serverUrl = "",
        string identity = "")
    {
        ulong currentEpoch;
        lock (_sync)
        {
            currentEpoch = _epoch;
        }

        return StoreOriginalFileForEpoch(
            BuildKey(serverUrl, identity, attachmentId, AttachmentVariant.Original),
            data,
            mimeType,
            currentEpoch);
    }

    /// <summary>
    /// Enqueues bounded (max concurrency <see cref="MaxConcurrentEagerDownloads"/>), deduplicated
    /// background <c>.original</c> downloads (in caller order; pass newest-first).
    /// Already-cached, active, queued, and <see cref="OriginalDownloadStatus.Failed"/> entries are skipped
    /// so passive re-renders never trigger duplicate downloads or infinite retry loops.
    /// </summary>
    public void EnqueueEagerOriginalDownloads(
        IReadOnlyList<string> attachmentIds,
        Func<string, CancellationToken, Task<byte[]>> loader,
        Func<string, string?>? mimeTypeProvider = null,
        string serverUrl = "",
        string identity = "")
    {
        ArgumentNullException.ThrowIfNull(attachmentIds);
        ArgumentNullException.ThrowIfNull(loader);
        if (attachmentIds.Count == 0 || Volatile.Read(ref _disposed) != 0)
        {
            return;
        }

        var seen = new HashSet<string>(StringComparer.Ordinal);
        var changesToEmit = new List<(string AttachmentId, OriginalDownloadState State)>();
        List<(EagerQueueItem Item, long TrackerToken, ScopeTokenHolder ScopeHolder)> toStart;

        lock (_sync)
        {
            if (_disposed != 0)
            {
                return;
            }

            ulong currentEpoch = _epoch;
            foreach (string rawId in attachmentIds)
            {
                if (!AttachmentUploadLimits.IsValidAttachmentId(rawId) || !seen.Add(rawId))
                {
                    continue;
                }

                var key = BuildKey(serverUrl, identity, rawId, AttachmentVariant.Original);

                if (TryValidateDiskHitLocked(key, out DiskEntry? diskHit))
                {
                    var ready = OriginalDownloadState.Ready(diskHit.FilePath);
                    SetOriginalStateLocked(rawId, ready, changesToEmit);
                    continue;
                }

                if (_activeEager.ContainsKey(rawId) || _queuedEagerIds.Contains(rawId))
                {
                    continue;
                }

                // Passive re-renders on Failed or terminal Expired entries never auto-retry.
                if (_originalStates.TryGetValue(rawId, out OriginalDownloadState? existing)
                    && (existing.Status == OriginalDownloadStatus.Failed
                        || existing.Status == OriginalDownloadStatus.Expired))
                {
                    continue;
                }

                // Promote any running hover prefetch for the same key so unhover will not cancel it.
                if (_inflightPrefetches.TryGetValue(key, out InFlightPrefetch? inflight)
                    && inflight.Epoch == currentEpoch)
                {
                    inflight.IsEager = true;
                }

                _eagerQueue.AddLast(new EagerQueueItem
                {
                    Key = key,
                    Loader = loader,
                    MimeType = mimeTypeProvider?.Invoke(rawId),
                    Epoch = currentEpoch,
                });
                _queuedEagerIds.Add(rawId);
                SetOriginalStateLocked(rawId, OriginalDownloadState.Downloading, changesToEmit);
            }

            toStart = PumpEagerQueueLocked(changesToEmit);
        }

        NotifyStateObservers(changesToEmit);
        StartEagerWorkers(toStart);
    }

    /// <summary>
    /// Explicitly retries a <see cref="OriginalDownloadStatus.Failed"/> (or <see cref="OriginalDownloadStatus.Idle"/>)
    /// <c>.original</c> download at the front of the bounded queue.
    /// </summary>
    public void RetryOriginalDownload(
        string attachmentId,
        Func<string, CancellationToken, Task<byte[]>> loader,
        string? mimeType = null,
        string serverUrl = "",
        string identity = "")
    {
        ArgumentNullException.ThrowIfNull(loader);
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId) || Volatile.Read(ref _disposed) != 0)
        {
            return;
        }

        var changesToEmit = new List<(string AttachmentId, OriginalDownloadState State)>();
        List<(EagerQueueItem Item, long TrackerToken, ScopeTokenHolder ScopeHolder)> toStart;

        lock (_sync)
        {
            if (_disposed != 0)
            {
                return;
            }

            ulong currentEpoch = _epoch;
            var key = BuildKey(serverUrl, identity, attachmentId, AttachmentVariant.Original);

            // Terminal Expired state never retries.
            if (_originalStates.TryGetValue(attachmentId, out OriginalDownloadState? existingState)
                && existingState.Status == OriginalDownloadStatus.Expired)
            {
                toStart = [];
            }
            else if (TryValidateDiskHitLocked(key, out DiskEntry? diskHit))
            {
                SetOriginalStateLocked(attachmentId, OriginalDownloadState.Ready(diskHit.FilePath), changesToEmit);
                toStart = [];
            }
            else if (_activeEager.ContainsKey(attachmentId) || _queuedEagerIds.Contains(attachmentId))
            {
                toStart = [];
            }
            else
            {
                if (_inflightPrefetches.TryGetValue(key, out InFlightPrefetch? inflight)
                    && inflight.Epoch == currentEpoch)
                {
                    inflight.IsEager = true;
                }

                // Front of queue so explicit user retry runs promptly.
                _eagerQueue.AddFirst(new EagerQueueItem
                {
                    Key = key,
                    Loader = loader,
                    MimeType = mimeType,
                    Epoch = currentEpoch,
                });
                _queuedEagerIds.Add(attachmentId);
                SetOriginalStateLocked(attachmentId, OriginalDownloadState.Downloading, changesToEmit);
                toStart = PumpEagerQueueLocked(changesToEmit);
            }
        }

        NotifyStateObservers(changesToEmit);
        StartEagerWorkers(toStart);
    }

    /// <summary>
    /// Cancels a hover-only prefetch request for <paramref name="attachmentId"/>.
    /// Never cancels an eager <c>.original</c> download.
    /// </summary>
    public void CancelPrefetch(
        string attachmentId,
        string serverUrl = "",
        string identity = "")
    {
        if (!AttachmentUploadLimits.IsValidAttachmentId(attachmentId))
        {
            return;
        }

        CancellationTokenSource? hoverCtsToCancel = null;
        var key = BuildKey(serverUrl, identity, attachmentId, AttachmentVariant.Original);

        lock (_sync)
        {
            if (_activeEager.ContainsKey(attachmentId) || _queuedEagerIds.Contains(attachmentId))
            {
                return;
            }

            if (_inflightPrefetches.TryGetValue(key, out InFlightPrefetch? inflight) && !inflight.IsEager)
            {
                hoverCtsToCancel = inflight.HoverCts;
            }
        }

        if (hoverCtsToCancel is not null)
        {
            try
            {
                hoverCtsToCancel.Cancel();
            }
            catch (ObjectDisposedException)
            {
            }
        }
    }

    /// <summary>Deterministically cancels active/queued downloads and clears all caches on channel switch.</summary>
    public void ClearForChannelSwitch() => Clear();

    /// <summary>Deterministically cancels active/queued downloads and clears all caches on server/identity switch.</summary>
    public void ClearForServerSwitch() => Clear();

    public void Clear()
    {
        ScopeTokenHolder previousHolder;
        List<string> filesToDelete;
        string? dirToRemove;
        List<(string AttachmentId, OriginalDownloadState State)> changesToEmit;

        lock (_sync)
        {
            _epoch++;
            _entries.Clear();
            _dimensions.Clear();
            _inflightPrefetches.Clear();
            _lruOrder.Clear();
            _totalBytes = 0;

            _eagerQueue.Clear();
            _queuedEagerIds.Clear();
            _activeEager.Clear();

            var clearedIds = new HashSet<string>(_originalStates.Keys, StringComparer.Ordinal);
            foreach (CacheKey diskKey in _diskEntries.Keys)
            {
                clearedIds.Add(diskKey.AttachmentId);
            }

            _originalStates.Clear();
            changesToEmit = new List<(string, OriginalDownloadState)>(clearedIds.Count);
            foreach (string id in clearedIds)
            {
                changesToEmit.Add((id, OriginalDownloadState.Idle));
            }

            filesToDelete = _diskEntries.Values.Select(e => e.FilePath).ToList();
            _diskEntries.Clear();
            _diskLruOrder.Clear();
            _diskTotalBytes = 0;

            dirToRemove = _diskDirectory;
            _diskDirectory = null;

            previousHolder = _scopeHolder;
            _scopeHolder = new ScopeTokenHolder();
        }

        previousHolder.CancelAndRelease();
        DeleteFilesBestEffort(filesToDelete);
        DeleteDirectoryBestEffort(dirToRemove);
        NotifyStateObservers(changesToEmit);
    }

    public void Dispose()
    {
        if (Interlocked.Exchange(ref _disposed, 1) != 0)
        {
            return;
        }

        Clear();

        ScopeTokenHolder finalHolder;
        lock (_sync)
        {
            finalHolder = _scopeHolder;
            _scopeHolder = new ScopeTokenHolder();
        }

        finalHolder.CancelAndRelease();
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
            if (_inflightPrefetches.TryGetValue(key, out InFlightPrefetch? existing)
                && existing.Epoch == _epoch)
            {
                return existing.Task;
            }

            ScopeTokenHolder scopeHolder = _scopeHolder;
            scopeHolder.AddRef();
            ulong currentEpoch = _epoch;
            long requestToken = ++_nextTrackerToken;
            var hoverCts = new CancellationTokenSource();
            Task<byte[]?> task = RunPrefetchAsync(
                key,
                currentEpoch,
                requestToken,
                loader,
                scopeHolder,
                hoverCts,
                cancellationToken);
            _inflightPrefetches[key] = new InFlightPrefetch
            {
                Epoch = currentEpoch,
                RequestToken = requestToken,
                Task = task,
                ScopeHolder = scopeHolder,
                HoverCts = hoverCts,
                IsEager = _activeEager.ContainsKey(attachmentId) || _queuedEagerIds.Contains(attachmentId),
            };
            return task;
        }
    }

    private async Task<byte[]?> RunPrefetchAsync(
        CacheKey key,
        ulong expectedEpoch,
        long requestToken,
        Func<CancellationToken, Task<byte[]>> loader,
        ScopeTokenHolder scopeHolder,
        CancellationTokenSource hoverCts,
        CancellationToken callerToken)
    {
        CancellationTokenSource? linked = null;
        try
        {
            linked = CancellationTokenSource.CreateLinkedTokenSource(
                scopeHolder.Token,
                hoverCts.Token,
                callerToken);
            byte[] data = await loader(linked.Token).ConfigureAwait(false);
            if (linked.IsCancellationRequested || data.Length == 0 || CurrentEpoch != expectedEpoch)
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
                if (_inflightPrefetches.TryGetValue(key, out InFlightPrefetch? current)
                    && current.Epoch == expectedEpoch
                    && current.RequestToken == requestToken)
                {
                    _inflightPrefetches.Remove(key);
                }
            }

            linked?.Dispose();
            hoverCts.Dispose();
            scopeHolder.Release();
        }
    }

    private List<(EagerQueueItem Item, long TrackerToken, ScopeTokenHolder ScopeHolder)> PumpEagerQueueLocked(
        List<(string AttachmentId, OriginalDownloadState State)> changesToEmit)
    {
        var toStart = new List<(EagerQueueItem, long, ScopeTokenHolder)>();

        while (_activeEager.Count < MaxConcurrentEagerDownloads && _eagerQueue.First is { } node)
        {
            EagerQueueItem item = node.Value;
            _eagerQueue.RemoveFirst();
            _queuedEagerIds.Remove(item.Key.AttachmentId);

            if (item.Epoch != _epoch || _activeEager.ContainsKey(item.Key.AttachmentId))
            {
                continue;
            }

            // Re-verify disk cache on dequeue; collect change to emit strictly outside lock.
            if (TryValidateDiskHitLocked(item.Key, out DiskEntry? diskHit))
            {
                SetOriginalStateLocked(item.Key.AttachmentId, OriginalDownloadState.Ready(diskHit.FilePath), changesToEmit);
                continue;
            }

            long trackerToken = ++_nextTrackerToken;
            ScopeTokenHolder scopeHolder = _scopeHolder;
            scopeHolder.AddRef();

            _activeEager[item.Key.AttachmentId] = new ActiveEagerEntry
            {
                TrackerToken = trackerToken,
                Epoch = item.Epoch,
            };
            SetOriginalStateLocked(item.Key.AttachmentId, OriginalDownloadState.Downloading, changesToEmit);
            toStart.Add((item, trackerToken, scopeHolder));
        }

        return toStart;
    }

    private void StartEagerWorkers(
        List<(EagerQueueItem Item, long TrackerToken, ScopeTokenHolder ScopeHolder)> toStart)
    {
        foreach ((EagerQueueItem item, long trackerToken, ScopeTokenHolder scopeHolder) in toStart)
        {
            _ = Task.Run(() => RunEagerDownloadAsync(item, trackerToken, scopeHolder));
        }
    }

    private async Task RunEagerDownloadAsync(
        EagerQueueItem item,
        long trackerToken,
        ScopeTokenHolder scopeHolder)
    {
        OriginalDownloadState? resultState = null;
        bool completedAtomically = false;
        try
        {
            CancellationToken token = scopeHolder.Token;
            if (token.IsCancellationRequested || !IsEpochAndTrackerCurrent(item.Key.AttachmentId, item.Epoch, trackerToken))
            {
                resultState = OriginalDownloadState.Idle;
                return;
            }

            byte[] data = await item.Loader(item.Key.AttachmentId, token).ConfigureAwait(false);
            if (token.IsCancellationRequested || !IsEpochAndTrackerCurrent(item.Key.AttachmentId, item.Epoch, trackerToken))
            {
                resultState = OriginalDownloadState.Idle;
                return;
            }

            if (data is null || data.Length == 0)
            {
                resultState = OriginalDownloadState.Failed("Download failed");
                return;
            }

            if (data.Length > MaxDiskBytes)
            {
                resultState = OriginalDownloadState.Failed("Image exceeds local cache limit.");
                return;
            }

            _ = StoreOriginalFileForEpoch(
                item.Key,
                data,
                item.MimeType,
                item.Epoch,
                expectedTrackerToken: trackerToken);
            completedAtomically = true;
        }
        catch (OperationCanceledException) when (scopeHolder.Token.IsCancellationRequested)
        {
            resultState = OriginalDownloadState.Idle;
        }
        catch (MumboApiException api) when (api.StatusCode == HttpStatusCode.Gone)
        {
            MarkExpiredCore(
                item.Key.ServerKey,
                item.Key.Identity,
                item.Key.AttachmentId,
                expectedEpoch: item.Epoch,
                expectedTrackerToken: trackerToken);
            completedAtomically = true;
        }
        catch (Exception ex)
        {
            resultState = OriginalDownloadState.Failed(SanitizeFailureMessage(ex));
        }
        finally
        {
            if (!completedAtomically)
            {
                CompleteEagerRequest(item.Key.AttachmentId, item.Epoch, trackerToken, resultState);
            }

            scopeHolder.Release();
        }
    }

    private void CompleteEagerRequest(
        string attachmentId,
        ulong expectedEpoch,
        long trackerToken,
        OriginalDownloadState? resultState)
    {
        var changesToEmit = new List<(string AttachmentId, OriginalDownloadState State)>();
        List<(EagerQueueItem Item, long TrackerToken, ScopeTokenHolder ScopeHolder)> toStart;

        lock (_sync)
        {
            // CRITICAL (epoch + trackerToken guard): stale completions never touch newer epochs/entries.
            if (_epoch != expectedEpoch
                || !_activeEager.TryGetValue(attachmentId, out ActiveEagerEntry? active)
                || active.TrackerToken != trackerToken)
            {
                return;
            }

            _activeEager.Remove(attachmentId);
            if (resultState is not null)
            {
                bool shouldSkipIdleOverReady =
                    resultState.Status == OriginalDownloadStatus.Idle
                    && _originalStates.TryGetValue(attachmentId, out OriginalDownloadState? existing)
                    && existing.Status == OriginalDownloadStatus.Ready;

                if (!shouldSkipIdleOverReady)
                {
                    SetOriginalStateLocked(attachmentId, resultState, changesToEmit);
                }
            }

            toStart = PumpEagerQueueLocked(changesToEmit);
        }

        NotifyStateObservers(changesToEmit);
        StartEagerWorkers(toStart);
    }

    private string? StoreOriginalFileForEpoch(
        CacheKey key,
        byte[] data,
        string? mimeType,
        ulong expectedEpoch,
        long? expectedTrackerToken = null)
    {
        if (data is null || data.Length == 0 || data.Length > MaxDiskBytes)
        {
            return null;
        }

        string resolvedMime = ResolveMimeType(mimeType, data);
        string? filePath;
        List<string> filesToDelete = [];
        var changesToEmit = new List<(string AttachmentId, OriginalDownloadState State)>();
        List<(EagerQueueItem Item, long TrackerToken, ScopeTokenHolder ScopeHolder)> toStart = [];

        lock (_sync)
        {
            if (_epoch != expectedEpoch || _disposed != 0)
            {
                return null;
            }

            if (expectedTrackerToken is { } expectedToken
                && (!_activeEager.TryGetValue(key.AttachmentId, out ActiveEagerEntry? active)
                    || active.Epoch != expectedEpoch
                    || active.TrackerToken != expectedToken))
            {
                return null;
            }

            string dir = EnsureDiskDirectoryLocked();
            string fileName = BuildSanitizedCacheFileName(key, resolvedMime);
            filePath = Path.GetFullPath(Path.Combine(dir, fileName));
            if (!IsPathInsideDirectory(filePath, dir))
            {
                throw new InvalidOperationException("Rejected attachment cache path outside cache directory.");
            }

            if (_diskEntries.Remove(key, out DiskEntry? existingDisk))
            {
                _diskTotalBytes -= existingDisk.ByteCount;
                _diskLruOrder.Remove(existingDisk.LruNode);
                if (!string.Equals(existingDisk.FilePath, filePath, StringComparison.Ordinal))
                {
                    TryDeleteFileBestEffort(existingDisk.FilePath);
                }
            }

            WriteFileWithRestrictivePermissions(filePath, data);

            LinkedListNode<CacheKey> lruNode = _diskLruOrder.AddLast(key);
            _diskEntries[key] = new DiskEntry
            {
                Key = key,
                FilePath = filePath,
                MimeType = resolvedMime,
                ByteCount = data.Length,
                LruNode = lruNode,
            };
            _diskTotalBytes += data.Length;

            while ((_diskTotalBytes > MaxDiskBytes || _diskEntries.Count > MaxDiskEntries)
                && _diskLruOrder.First is { } oldest)
            {
                _diskLruOrder.RemoveFirst();
                if (_diskEntries.Remove(oldest.Value, out DiskEntry? evicted))
                {
                    _diskTotalBytes -= evicted.ByteCount;
                    filesToDelete.Add(evicted.FilePath);
                    if (evicted.Key.Variant == AttachmentVariant.Original
                        && !string.Equals(evicted.Key.AttachmentId, key.AttachmentId, StringComparison.Ordinal))
                    {
                        SetOriginalStateLocked(evicted.Key.AttachmentId, OriginalDownloadState.Idle, changesToEmit);
                    }
                }
            }

            // Mirror into memory LRU when within memory budget for zero-I/O gallery opens.
            if (AttachmentUploadLimits.IsAllowedMimeType(resolvedMime) && data.Length <= MaxTotalBytes)
            {
                var copy = new byte[data.Length];
                Buffer.BlockCopy(data, 0, copy, 0, data.Length);
                SetMemoryLocked(key, copy, resolvedMime, trimmedEtag: null);
            }

            if (_diskEntries.TryGetValue(key, out DiskEntry? stored))
            {
                SetOriginalStateLocked(key.AttachmentId, OriginalDownloadState.Ready(stored.FilePath), changesToEmit);
                filePath = stored.FilePath;
            }
            else
            {
                SetOriginalStateLocked(key.AttachmentId, OriginalDownloadState.Idle, changesToEmit);
                filePath = null;
            }

            if (expectedTrackerToken is not null)
            {
                _activeEager.Remove(key.AttachmentId);
                toStart = PumpEagerQueueLocked(changesToEmit);
            }
        }

        DeleteFilesBestEffort(filesToDelete);
        NotifyStateObservers(changesToEmit);
        StartEagerWorkers(toStart);
        return filePath;
    }

    private void SetMemoryLocked(CacheKey key, byte[] copy, string normalizedMime, string? trimmedEtag)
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

    private bool IsEpochAndTrackerCurrent(string attachmentId, ulong expectedEpoch, long trackerToken)
    {
        lock (_sync)
        {
            return _epoch == expectedEpoch
                && _activeEager.TryGetValue(attachmentId, out ActiveEagerEntry? active)
                && active.TrackerToken == trackerToken;
        }
    }

    private bool TryValidateDiskHitLocked(CacheKey key, [NotNullWhen(true)] out DiskEntry? validEntry)
    {
        validEntry = null;
        if (_diskDirectory is null || !_diskEntries.TryGetValue(key, out DiskEntry? entry))
        {
            return false;
        }

        if (IsPathInsideDirectory(entry.FilePath, _diskDirectory) && File.Exists(entry.FilePath))
        {
            validEntry = entry;
            return true;
        }

        _diskEntries.Remove(key);
        _diskLruOrder.Remove(entry.LruNode);
        _diskTotalBytes = Math.Max(0, _diskTotalBytes - entry.ByteCount);
        return false;
    }

    private void SetOriginalStateLocked(
        string attachmentId,
        OriginalDownloadState nextState,
        List<(string AttachmentId, OriginalDownloadState State)> changesToEmit)
    {
        if (nextState.Status == OriginalDownloadStatus.Idle)
        {
            if (_originalStates.Remove(attachmentId))
            {
                changesToEmit.Add((attachmentId, OriginalDownloadState.Idle));
            }

            return;
        }

        if (_originalStates.TryGetValue(attachmentId, out OriginalDownloadState? current) && current == nextState)
        {
            return;
        }

        _originalStates[attachmentId] = nextState;
        changesToEmit.Add((attachmentId, nextState));
    }

    private void NotifyStateObservers(List<(string AttachmentId, OriginalDownloadState State)> changes)
    {
        if (changes.Count == 0)
        {
            return;
        }

        Action<string, OriginalDownloadState>[] observers;
        EventHandler<OriginalDownloadStateChangedEventArgs>? handler;
        lock (_sync)
        {
            observers = _stateObservers.Count > 0 ? _stateObservers.Values.ToArray() : [];
            handler = OriginalDownloadStateChanged;
        }

        if (observers.Length == 0 && handler is null)
        {
            return;
        }

        foreach ((string attachmentId, OriginalDownloadState state) in changes)
        {
            if (handler is not null)
            {
                handler.Invoke(this, new OriginalDownloadStateChangedEventArgs(attachmentId, state));
            }

            foreach (Action<string, OriginalDownloadState> observer in observers)
            {
                observer(attachmentId, state);
            }
        }
    }

    private string EnsureDiskDirectoryLocked()
    {
        if (_diskDirectory is not null && Directory.Exists(_diskDirectory))
        {
            return _diskDirectory;
        }

        string dir = Path.GetFullPath(Path.Combine(_diskBaseDirectory, _diskSubdirectoryName));
        if (!IsPathInsideDirectory(dir, _diskBaseDirectory))
        {
            throw new InvalidOperationException("Rejected cache directory outside base temp path.");
        }

        if (!OperatingSystem.IsWindows())
        {
            const UnixFileMode dirMode = UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute;
            Directory.CreateDirectory(dir, dirMode);
            File.SetUnixFileMode(dir, dirMode);
        }
        else
        {
            Directory.CreateDirectory(dir);
        }

        _diskDirectory = dir;
        return dir;
    }

    private static void WriteFileWithRestrictivePermissions(string filePath, byte[] data)
    {
        var options = new FileStreamOptions
        {
            Mode = FileMode.Create,
            Access = FileAccess.Write,
            Share = FileShare.None,
        };

        if (!OperatingSystem.IsWindows())
        {
            const UnixFileMode fileMode = UnixFileMode.UserRead | UnixFileMode.UserWrite;
            options.UnixCreateMode = fileMode;
            using (var fs = new FileStream(filePath, options))
            {
                fs.Write(data, 0, data.Length);
            }

            File.SetUnixFileMode(filePath, fileMode);
            return;
        }

        using var winFs = new FileStream(filePath, options);
        winFs.Write(data, 0, data.Length);
    }

    private static string BuildSanitizedCacheFileName(CacheKey key, string mimeType)
    {
        string raw = $"{key.ServerKey}|{key.Identity}|{key.AttachmentId}|{key.Variant}";
        byte[] hash = SHA256.HashData(Encoding.UTF8.GetBytes(raw));
        string hex = Convert.ToHexString(hash[..12]).ToLowerInvariant();
        string prefix = key.Variant == AttachmentVariant.LiveVideo ? "live" : "orig";
        string ext = mimeType switch
        {
            "image/png" => "png",
            "image/jpeg" => "jpg",
            "image/gif" => "gif",
            "image/webp" => "webp",
            "video/mp4" => "mp4",
            "video/quicktime" => "mov",
            _ => "bin",
        };
        return $"{prefix}-{hex}.{ext}";
    }

    private static string ResolveMimeType(string? mimeType, byte[] data)
    {
        if (!string.IsNullOrWhiteSpace(mimeType))
        {
            string normalized = AttachmentUploadLimits.NormalizeMimeType(mimeType);
            if (AttachmentUploadLimits.IsAllowedMimeType(normalized)
                || AttachmentUploadLimits.IsAllowedLiveVideoMimeType(normalized))
            {
                return normalized;
            }
        }

        if (data.Length >= 12
            && data[4] == 'f' && data[5] == 't' && data[6] == 'y' && data[7] == 'p')
        {
            if (data[8] == 'q' && data[9] == 't' && data[10] == ' ' && data[11] == ' ')
            {
                return "video/quicktime";
            }

            return "video/mp4";
        }

        if (data.Length >= 8
            && data[0] == 0x89 && data[1] == 0x50 && data[2] == 0x4E && data[3] == 0x47)
        {
            return "image/png";
        }

        if (data.Length >= 3 && data[0] == 0xFF && data[1] == 0xD8 && data[2] == 0xFF)
        {
            return "image/jpeg";
        }

        if (data.Length >= 6
            && data[0] == 'G' && data[1] == 'I' && data[2] == 'F')
        {
            return "image/gif";
        }

        if (data.Length >= 12
            && data[0] == 'R' && data[1] == 'I' && data[2] == 'F' && data[3] == 'F'
            && data[8] == 'W' && data[9] == 'E' && data[10] == 'B' && data[11] == 'P')
        {
            return "image/webp";
        }

        return "application/octet-stream";
    }

    private static bool IsPathInsideDirectory(string candidatePath, string directoryPath)
    {
        string normalizedDir = Path.GetFullPath(directoryPath).TrimEnd(Path.DirectorySeparatorChar, Path.AltDirectorySeparatorChar)
            + Path.DirectorySeparatorChar;
        string normalizedCandidate = Path.GetFullPath(candidatePath);
        StringComparison comparison = OperatingSystem.IsWindows()
            ? StringComparison.OrdinalIgnoreCase
            : StringComparison.Ordinal;
        return normalizedCandidate.StartsWith(normalizedDir, comparison);
    }

    /// <summary>
    /// Maps download exceptions to concise, zero-secret user-facing error strings.
    /// Never echoes URLs, tokens, headers, or local file paths.
    /// </summary>
    public static string SanitizeFailureMessage(Exception ex) => ex switch
    {
        TimeoutException or TaskCanceledException => "Request timed out",
        MumboApiException api when api.StatusCode == HttpStatusCode.Gone => ExpiredMediaLabel.EnglishTitle,
        MumboApiException api when api.StatusCode == HttpStatusCode.RequestTimeout => "Request timed out",
        MumboApiException api when api.StatusCode is HttpStatusCode.Unauthorized or HttpStatusCode.Forbidden => "Access denied",
        MumboApiException api when api.StatusCode == HttpStatusCode.NotFound => "Image not found",
        HttpRequestException { StatusCode: HttpStatusCode.NotFound } => "Image not found",
        HttpRequestException => "Unable to reach server",
        IOException => "Network connection lost",
        UnauthorizedAccessException => "Access denied",
        _ => "Download failed",
    };

    private static void DeleteFilesBestEffort(List<string> paths)
    {
        foreach (string path in paths)
        {
            TryDeleteFileBestEffort(path);
        }
    }

    private static void TryDeleteFileBestEffort(string path)
    {
        try
        {
            if (File.Exists(path))
            {
                File.Delete(path);
            }
        }
        catch
        {
        }
    }

    private static void DeleteDirectoryBestEffort(string? directoryPath)
    {
        if (string.IsNullOrEmpty(directoryPath))
        {
            return;
        }

        try
        {
            if (Directory.Exists(directoryPath))
            {
                Directory.Delete(directoryPath, recursive: true);
            }
        }
        catch
        {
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
