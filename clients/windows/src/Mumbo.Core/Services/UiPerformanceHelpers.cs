using System.Diagnostics.CodeAnalysis;
using System.Globalization;
using System.Security.Cryptography;
using Mumbo.Core.Models;

namespace Mumbo.Core.Services;

/// <summary>High-level incremental update plan produced by <see cref="TimelineDiffPlanner"/>.</summary>
public enum TimelineDiffKind
{
    /// <summary>No message rows or delivery/grouping states changed.</summary>
    NoOp = 0,

    /// <summary>Existing prefix matches; only new tail rows are appended (plus optional tail neighbor rebuilds).</summary>
    AppendTail = 1,

    /// <summary>Same message IDs and order; only targeted rows need delivery, receipt, or render patching.</summary>
    PatchInPlace = 2,

    /// <summary>A targeted insert/remove occurred inside the timeline without requiring full teardown.</summary>
    TargetedSplice = 3,

    /// <summary>Timeline shape, theme/connection/identity, or large fraction of rows changed; rebuild fully.</summary>
    Reset = 4,
}

/// <summary>Context flags that affect how every chat row is rendered.</summary>
public readonly record struct TimelineRenderContext(
    string? LocalIdentity,
    bool IsConnected,
    bool IsRightToLeft,
    bool IsDirectConversation)
{
    public bool MatchesLayoutOf(TimelineRenderContext other) =>
        string.Equals(LocalIdentity, other.LocalIdentity, StringComparison.Ordinal)
        && IsConnected == other.IsConnected
        && IsRightToLeft == other.IsRightToLeft
        && IsDirectConversation == other.IsDirectConversation;
}

/// <summary>Delivery override snapshot for a single outgoing message ID.</summary>
public readonly record struct MessageDeliveryOverride(
    ChatMessageDeliveryState State,
    string? ErrorReason = null);

/// <summary>Precomputed immutable snapshot of a single message row's render inputs.</summary>
public sealed record TimelineRowSnapshot(
    string MessageId,
    ChatMessage Message,
    BubbleGroupPosition Position,
    bool IsLocal,
    bool ShowTimeSeparator,
    bool ShowSenderHeader,
    bool ShowDeliveredCaption,
    ChatMessageDeliveryState DeliveryState,
    string? DeliveryErrorReason,
    string ContentSignature,
    string DeliverySignature);

/// <summary>Deterministic incremental diff plan between two timeline snapshots.</summary>
public sealed class TimelineDiffPlan
{
    public static TimelineDiffPlan NoOp(IReadOnlyList<TimelineRowSnapshot> rows) =>
        new(
            TimelineDiffKind.NoOp,
            rows,
            appendStartIndex: rows.Count,
            rebuildIndices: [],
            patchDeliveryIndices: [],
            spliceIndex: -1,
            spliceIsInsert: false);

    public TimelineDiffPlan(
        TimelineDiffKind kind,
        IReadOnlyList<TimelineRowSnapshot> nextRows,
        int appendStartIndex,
        IReadOnlyList<int> rebuildIndices,
        IReadOnlyList<int> patchDeliveryIndices,
        int spliceIndex = -1,
        bool spliceIsInsert = false)
    {
        Kind = kind;
        NextRows = nextRows;
        AppendStartIndex = appendStartIndex;
        RebuildIndices = rebuildIndices;
        PatchDeliveryIndices = patchDeliveryIndices;
        SpliceIndex = spliceIndex;
        SpliceIsInsert = spliceIsInsert;
    }

    public TimelineDiffKind Kind { get; }

    public IReadOnlyList<TimelineRowSnapshot> NextRows { get; }

    /// <summary>First index in <see cref="NextRows"/> to append when <see cref="Kind"/> is <see cref="TimelineDiffKind.AppendTail"/>.</summary>
    public int AppendStartIndex { get; }

    /// <summary>Sorted indices whose rendered row visual must be rebuilt in place.</summary>
    public IReadOnlyList<int> RebuildIndices { get; }

    /// <summary>Sorted indices whose delivery/receipt chrome changed while bubble content remained identical.</summary>
    public IReadOnlyList<int> PatchDeliveryIndices { get; }

    /// <summary>Target index for a single insert or remove when <see cref="Kind"/> is <see cref="TimelineDiffKind.TargetedSplice"/>.</summary>
    public int SpliceIndex { get; }

    /// <summary><see langword="true"/> for single insert, <see langword="false"/> for single remove.</summary>
    public bool SpliceIsInsert { get; }
}

/// <summary>
/// Pure-C# deterministic timeline diff planner for WinUI 3 <c>MessagesPane</c>.
/// Avoids destructive full-list teardown on message append, delivery-state transitions,
/// read-receipt updates, and targeted single insert/remove operations.
/// </summary>
public static class TimelineDiffPlanner
{
    /// <summary>Computes per-row snapshots including grouping, time separators, headers, and signatures.</summary>
    public static IReadOnlyList<TimelineRowSnapshot> BuildSnapshots(
        IReadOnlyList<ChatMessage> messages,
        TimelineRenderContext context,
        IReadOnlyDictionary<string, MessageDeliveryOverride>? deliveryOverrides = null)
    {
        ArgumentNullException.ThrowIfNull(messages);
        if (messages.Count == 0)
        {
            return [];
        }

        IReadOnlyList<BubbleGroupPosition> positions = BubbleGroupingHelper.ComputeGroupPositions(messages);
        int latestOutgoingIndex = FindLatestOutgoingIndex(messages, context.LocalIdentity);
        var snapshots = new TimelineRowSnapshot[messages.Count];

        for (int i = 0; i < messages.Count; i++)
        {
            ChatMessage message = messages[i];
            ChatMessage? prev = i > 0 ? messages[i - 1] : null;
            BubbleGroupPosition pos = positions[i];
            bool isLocal = !string.IsNullOrWhiteSpace(context.LocalIdentity)
                && string.Equals(message.SenderIdentity, context.LocalIdentity, StringComparison.Ordinal);

            bool showTimeSep = !message.IsSystem && BubbleGroupingHelper.ShouldShowTimeSeparator(prev, message);
            bool showSenderHeader = !message.IsSystem
                && (!isLocal || (message.IsDirectMessage && !context.IsDirectConversation))
                && pos is BubbleGroupPosition.Single or BubbleGroupPosition.First;

            (ChatMessageDeliveryState deliveryState, string? errorReason) =
                deliveryOverrides is not null
                && !string.IsNullOrEmpty(message.Id)
                && deliveryOverrides.TryGetValue(message.Id, out MessageDeliveryOverride ov)
                    ? (ov.State, ov.ErrorReason)
                    : (ChatMessageDeliveryState.Sent, null);

            bool showDeliveredCaption = isLocal
                && deliveryState == ChatMessageDeliveryState.Sent
                && i == latestOutgoingIndex;

            string contentSig = BuildContentSignature(message, pos, isLocal, context, showTimeSep, showSenderHeader);
            string deliverySig = BuildDeliverySignature(deliveryState, errorReason, showDeliveredCaption);

            snapshots[i] = new TimelineRowSnapshot(
                MessageId: message.Id ?? string.Empty,
                Message: message,
                Position: pos,
                IsLocal: isLocal,
                ShowTimeSeparator: showTimeSep,
                ShowSenderHeader: showSenderHeader,
                ShowDeliveredCaption: showDeliveredCaption,
                DeliveryState: deliveryState,
                DeliveryErrorReason: errorReason,
                ContentSignature: contentSig,
                DeliverySignature: deliverySig);
        }

        return snapshots;
    }

    /// <summary>Plans the minimal UI patch required to transition from <paramref name="previousRows"/> to <paramref name="nextRows"/>.</summary>
    public static TimelineDiffPlan Plan(
        IReadOnlyList<TimelineRowSnapshot> previousRows,
        TimelineRenderContext previousContext,
        IReadOnlyList<TimelineRowSnapshot> nextRows,
        TimelineRenderContext nextContext)
    {
        ArgumentNullException.ThrowIfNull(previousRows);
        ArgumentNullException.ThrowIfNull(nextRows);

        if (!previousContext.MatchesLayoutOf(nextContext))
        {
            return new TimelineDiffPlan(TimelineDiffKind.Reset, nextRows, 0, [], []);
        }

        int prevCount = previousRows.Count;
        int nextCount = nextRows.Count;

        if (prevCount == 0 && nextCount == 0)
        {
            return TimelineDiffPlan.NoOp(nextRows);
        }

        if (prevCount == 0 || nextCount == 0)
        {
            return new TimelineDiffPlan(TimelineDiffKind.Reset, nextRows, 0, [], []);
        }

        // Case 1: Same length — check for exact NoOp or targeted in-place patches.
        if (prevCount == nextCount)
        {
            if (IdsMatch(previousRows, nextRows))
            {
                var rebuild = new List<int>();
                var deliveryPatch = new List<int>();

                for (int i = 0; i < prevCount; i++)
                {
                    TimelineRowSnapshot oldRow = previousRows[i];
                    TimelineRowSnapshot newRow = nextRows[i];
                    bool contentChanged = !string.Equals(oldRow.ContentSignature, newRow.ContentSignature, StringComparison.Ordinal);
                    bool deliveryChanged = !string.Equals(oldRow.DeliverySignature, newRow.DeliverySignature, StringComparison.Ordinal);

                    if (contentChanged)
                    {
                        rebuild.Add(i);
                    }
                    else if (deliveryChanged)
                    {
                        deliveryPatch.Add(i);
                    }
                }

                if (rebuild.Count == 0 && deliveryPatch.Count == 0)
                {
                    return TimelineDiffPlan.NoOp(nextRows);
                }

                // If too many rows changed structurally, a clean reset is cheaper.
                if (rebuild.Count > Math.Max(4, prevCount / 4))
                {
                    return new TimelineDiffPlan(TimelineDiffKind.Reset, nextRows, 0, [], []);
                }

                return new TimelineDiffPlan(
                    TimelineDiffKind.PatchInPlace,
                    nextRows,
                    appendStartIndex: nextCount,
                    rebuildIndices: rebuild,
                    patchDeliveryIndices: deliveryPatch);
            }

            return new TimelineDiffPlan(TimelineDiffKind.Reset, nextRows, 0, [], []);
        }

        // Case 2: Pure tail append(s) — existing prefix IDs match.
        if (nextCount > prevCount && PrefixIdsMatch(previousRows, nextRows, prevCount))
        {
            var rebuild = new List<int>();
            var deliveryPatch = new List<int>();

            for (int i = 0; i < prevCount; i++)
            {
                TimelineRowSnapshot oldRow = previousRows[i];
                TimelineRowSnapshot newRow = nextRows[i];
                bool contentChanged = !string.Equals(oldRow.ContentSignature, newRow.ContentSignature, StringComparison.Ordinal);
                bool deliveryChanged = !string.Equals(oldRow.DeliverySignature, newRow.DeliverySignature, StringComparison.Ordinal);

                if (contentChanged)
                {
                    rebuild.Add(i);
                }
                else if (deliveryChanged)
                {
                    deliveryPatch.Add(i);
                }
            }

            if (rebuild.Count > Math.Max(4, prevCount / 4))
            {
                return new TimelineDiffPlan(TimelineDiffKind.Reset, nextRows, 0, [], []);
            }

            return new TimelineDiffPlan(
                TimelineDiffKind.AppendTail,
                nextRows,
                appendStartIndex: prevCount,
                rebuildIndices: rebuild,
                patchDeliveryIndices: deliveryPatch);
        }

        // Case 3: Single middle insert (e.g., optimistic reconcile or late history message).
        if (nextCount == prevCount + 1 && TryFindSingleInsertIndex(previousRows, nextRows, out int insertIndex))
        {
            var rebuild = new List<int>();
            var deliveryPatch = new List<int>();

            for (int oldIdx = 0; oldIdx < prevCount; oldIdx++)
            {
                int newIdx = oldIdx >= insertIndex ? oldIdx + 1 : oldIdx;
                TimelineRowSnapshot oldRow = previousRows[oldIdx];
                TimelineRowSnapshot newRow = nextRows[newIdx];
                if (!string.Equals(oldRow.ContentSignature, newRow.ContentSignature, StringComparison.Ordinal))
                {
                    rebuild.Add(newIdx);
                }
                else if (!string.Equals(oldRow.DeliverySignature, newRow.DeliverySignature, StringComparison.Ordinal))
                {
                    deliveryPatch.Add(newIdx);
                }
            }

            if (rebuild.Count > Math.Max(4, nextCount / 4))
            {
                return new TimelineDiffPlan(TimelineDiffKind.Reset, nextRows, 0, [], []);
            }

            return new TimelineDiffPlan(
                TimelineDiffKind.TargetedSplice,
                nextRows,
                appendStartIndex: nextCount,
                rebuildIndices: rebuild,
                patchDeliveryIndices: deliveryPatch,
                spliceIndex: insertIndex,
                spliceIsInsert: true);
        }

        // Case 4: Single remove (e.g., deleted message or failed optimistic rollback).
        if (prevCount == nextCount + 1 && TryFindSingleInsertIndex(nextRows, previousRows, out int removeIndex))
        {
            var rebuild = new List<int>();
            var deliveryPatch = new List<int>();

            for (int newIdx = 0; newIdx < nextCount; newIdx++)
            {
                int oldIdx = newIdx >= removeIndex ? newIdx + 1 : newIdx;
                TimelineRowSnapshot oldRow = previousRows[oldIdx];
                TimelineRowSnapshot newRow = nextRows[newIdx];
                if (!string.Equals(oldRow.ContentSignature, newRow.ContentSignature, StringComparison.Ordinal))
                {
                    rebuild.Add(newIdx);
                }
                else if (!string.Equals(oldRow.DeliverySignature, newRow.DeliverySignature, StringComparison.Ordinal))
                {
                    deliveryPatch.Add(newIdx);
                }
            }

            if (rebuild.Count > Math.Max(4, Math.Max(1, nextCount / 4)))
            {
                return new TimelineDiffPlan(TimelineDiffKind.Reset, nextRows, 0, [], []);
            }

            return new TimelineDiffPlan(
                TimelineDiffKind.TargetedSplice,
                nextRows,
                appendStartIndex: nextCount,
                rebuildIndices: rebuild,
                patchDeliveryIndices: deliveryPatch,
                spliceIndex: removeIndex,
                spliceIsInsert: false);
        }

        return new TimelineDiffPlan(TimelineDiffKind.Reset, nextRows, 0, [], []);
    }

    private static int FindLatestOutgoingIndex(IReadOnlyList<ChatMessage> messages, string? localIdentity)
    {
        if (string.IsNullOrWhiteSpace(localIdentity))
        {
            return -1;
        }

        for (int i = messages.Count - 1; i >= 0; i--)
        {
            ChatMessage candidate = messages[i];
            if (!candidate.IsSystem && string.Equals(candidate.SenderIdentity, localIdentity, StringComparison.Ordinal))
            {
                return i;
            }
        }

        return -1;
    }

    private static bool IdsMatch(IReadOnlyList<TimelineRowSnapshot> a, IReadOnlyList<TimelineRowSnapshot> b)
    {
        for (int i = 0; i < a.Count; i++)
        {
            if (string.IsNullOrEmpty(a[i].MessageId)
                || !string.Equals(a[i].MessageId, b[i].MessageId, StringComparison.Ordinal))
            {
                return false;
            }
        }

        return true;
    }

    private static bool PrefixIdsMatch(
        IReadOnlyList<TimelineRowSnapshot> prefix,
        IReadOnlyList<TimelineRowSnapshot> full,
        int count)
    {
        for (int i = 0; i < count; i++)
        {
            if (string.IsNullOrEmpty(prefix[i].MessageId)
                || !string.Equals(prefix[i].MessageId, full[i].MessageId, StringComparison.Ordinal))
            {
                return false;
            }
        }

        return true;
    }

    private static bool TryFindSingleInsertIndex(
        IReadOnlyList<TimelineRowSnapshot> shorter,
        IReadOnlyList<TimelineRowSnapshot> longer,
        out int insertIndex)
    {
        insertIndex = -1;
        if (longer.Count != shorter.Count + 1)
        {
            return false;
        }

        int i = 0;
        int j = 0;
        while (i < shorter.Count && j < longer.Count)
        {
            if (string.IsNullOrEmpty(shorter[i].MessageId) || string.IsNullOrEmpty(longer[j].MessageId))
            {
                return false;
            }

            if (string.Equals(shorter[i].MessageId, longer[j].MessageId, StringComparison.Ordinal))
            {
                i++;
                j++;
                continue;
            }

            if (insertIndex >= 0)
            {
                return false;
            }

            insertIndex = j;
            j++;
        }

        if (insertIndex < 0)
        {
            insertIndex = longer.Count - 1;
        }

        return i == shorter.Count;
    }

    private static string BuildContentSignature(
        ChatMessage m,
        BubbleGroupPosition pos,
        bool isLocal,
        TimelineRenderContext ctx,
        bool showTimeSep,
        bool showSenderHeader)
    {
        string attachments = m.AttachmentIds is { Count: > 0 }
            ? string.Join(",", m.AttachmentIds)
            : string.Empty;
        string mentions = m.MentionIdentities is { Count: > 0 }
            ? string.Join(",", m.MentionIdentities)
            : string.Empty;
        string editedMs = m.EditedAt?.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture) ?? string.Empty;
        string deletedMs = m.DeletedAt?.ToUnixTimeMilliseconds().ToString(CultureInfo.InvariantCulture) ?? string.Empty;
        string reactions = m.Reactions is { Count: > 0 }
            ? string.Join(",", m.Reactions.Select(r => string.Create(CultureInfo.InvariantCulture, $"{r.Emoji}:{r.Count}:{(r.ReactedByMe ? 1 : 0)}")))
            : string.Empty;
        return string.Create(
            CultureInfo.InvariantCulture,
            $"{m.Id}|{(m.IsSystem ? 1 : 0)}|{(m.IsDirectMessage ? 1 : 0)}|{m.ChannelId}|{(int)pos}|{(isLocal ? 1 : 0)}|{(ctx.IsConnected ? 1 : 0)}|{(ctx.IsRightToLeft ? 1 : 0)}|{(ctx.IsDirectConversation ? 1 : 0)}|{(showTimeSep ? 1 : 0)}|{(showSenderHeader ? 1 : 0)}|{m.SenderIdentity}|{m.SenderDisplayName}|{m.SentAt.ToUnixTimeMilliseconds()}|{m.Seq}|{m.MentionAll}|{mentions}|{attachments}|{editedMs}|{deletedMs}|{m.ReplyToId ?? string.Empty}|{reactions}|{m.Body}");
    }

    private static string BuildDeliverySignature(
        ChatMessageDeliveryState state,
        string? errorReason,
        bool showDeliveredCaption) =>
        $"{(int)state}|{(showDeliveredCaption ? 1 : 0)}|{errorReason ?? string.Empty}";
}

/// <summary>Budget constants and key/size helpers for bounded decoded image and avatar caches.</summary>
public static class DecodedImageBudget
{
    public const int ThumbnailMaxEntries = 128;
    public const long ThumbnailMaxEstimatedBytes = 64L * 1024L * 1024L;
    public const int AvatarMaxEntries = 192;
    public const long AvatarMaxEstimatedBytes = 16L * 1024L * 1024L;
    public const int DefaultPhotoStackDecodePixelWidth = 560;
    public const int DefaultChannelAvatarDecodePixelWidth = 44;

    /// <summary>Estimates RGBA decoded bitmap memory in bytes with overflow protection.</summary>
    public static long EstimateDecodedBytes(int width, int height, int bytesPerPixel = 4)
    {
        int safeBpp = Math.Max(1, bytesPerPixel);
        if (width <= 0 || height <= 0)
        {
            return 64L * 1024L; // Conservative fallback estimate when intrinsic dimensions are unavailable.
        }

        long pixels = (long)width * height;
        if (pixels > long.MaxValue / safeBpp)
        {
            return long.MaxValue / 4;
        }

        return pixels * safeBpp;
    }

    /// <summary>Builds a deterministic cache key incorporating requested decode dimensions.</summary>
    public static string BuildSizedKey(string baseKey, int decodePixelWidth, int decodePixelHeight)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(baseKey);
        return string.Create(
            CultureInfo.InvariantCulture,
            $"{baseKey}|w={Math.Max(0, decodePixelWidth)}|h={Math.Max(0, decodePixelHeight)}");
    }

    /// <summary>Builds a scoped avatar cache key keyed by user ID, optional ETag, and decode dimensions.</summary>
    public static string BuildAvatarKey(string userId, string? etag, int decodePixelWidth, int decodePixelHeight)
    {
        string normalizedUser = userId.Trim();
        string normalizedEtag = string.IsNullOrWhiteSpace(etag) ? "none" : etag.Trim();
        return string.Create(
            CultureInfo.InvariantCulture,
            $"av:{normalizedUser}|et={normalizedEtag}|w={Math.Max(0, decodePixelWidth)}|h={Math.Max(0, decodePixelHeight)}");
    }

    /// <summary>Builds a collision-resistant SHA-256 content key for raw image/avatar byte arrays.</summary>
    public static string BuildContentKey(string prefix, ReadOnlySpan<byte> bytes, int decodePixelWidth, int decodePixelHeight)
    {
        Span<byte> hash = stackalloc byte[32];
        SHA256.HashData(bytes, hash);
        string hex = Convert.ToHexString(hash[..12]); // 96-bit prefix is plenty for in-memory session LRU keys.
        return string.Create(
            CultureInfo.InvariantCulture,
            $"{prefix}:{hex}|l={bytes.Length}|w={Math.Max(0, decodePixelWidth)}|h={Math.Max(0, decodePixelHeight)}");
    }
}

/// <summary>
/// Thread-safe bounded LRU decoded-image/avatar cache with both entry-count and estimated-byte caps
/// plus monotonic generation tracking to drop stale async decodes across disconnect or channel switch.
/// </summary>
public sealed class BoundedImageLruCache<TValue>
    where TValue : class
{
    private readonly record struct CacheEntry(string Key, TValue Value, long EstimatedBytes);

    private readonly object _sync = new();
    private readonly Dictionary<string, LinkedListNode<CacheEntry>> _map = new(StringComparer.Ordinal);
    private readonly LinkedList<CacheEntry> _lru = new();
    private readonly Action<string, TValue>? _onEvict;
    private long _currentEstimatedBytes;
    private long _generation = 1;

    public BoundedImageLruCache(
        int maxEntries,
        long maxEstimatedBytes,
        Action<string, TValue>? onEvict = null)
    {
        if (maxEntries <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxEntries), "Max entries must be positive.");
        }

        if (maxEstimatedBytes <= 0)
        {
            throw new ArgumentOutOfRangeException(nameof(maxEstimatedBytes), "Max estimated bytes must be positive.");
        }

        MaxEntries = maxEntries;
        MaxEstimatedBytes = maxEstimatedBytes;
        _onEvict = onEvict;
    }

    public int MaxEntries { get; }

    public long MaxEstimatedBytes { get; }

    public int Count
    {
        get
        {
            lock (_sync)
            {
                return _map.Count;
            }
        }
    }

    public long CurrentEstimatedBytes
    {
        get
        {
            lock (_sync)
            {
                return _currentEstimatedBytes;
            }
        }
    }

    public long CurrentGeneration => Volatile.Read(ref _generation);

    public bool TryGet(string key, [MaybeNullWhen(false)] out TValue value)
    {
        if (string.IsNullOrEmpty(key))
        {
            value = null;
            return false;
        }

        lock (_sync)
        {
            if (!_map.TryGetValue(key, out LinkedListNode<CacheEntry>? node))
            {
                value = null;
                return false;
            }

            _lru.Remove(node);
            _lru.AddFirst(node);
            value = node.Value.Value;
            return true;
        }
    }

    /// <summary>
    /// Stores <paramref name="value"/> if <paramref name="expectedGeneration"/> still matches the active cache generation
    /// and the single item fits inside <see cref="MaxEstimatedBytes"/>.
    /// Returns <see langword="true"/> when cached, or <see langword="false"/> if rejected as stale or oversized.
    /// </summary>
    public bool Set(string key, TValue value, long estimatedBytes, long expectedGeneration)
    {
        ArgumentException.ThrowIfNullOrWhiteSpace(key);
        ArgumentNullException.ThrowIfNull(value);

        long safeBytes = Math.Max(0L, estimatedBytes);
        if (safeBytes > MaxEstimatedBytes)
        {
            return false;
        }

        List<(string Key, TValue Value)>? evicted = null;
        lock (_sync)
        {
            if (Volatile.Read(ref _generation) != expectedGeneration)
            {
                return false;
            }

            if (_map.TryGetValue(key, out LinkedListNode<CacheEntry>? existing))
            {
                _currentEstimatedBytes -= existing.Value.EstimatedBytes;
                _lru.Remove(existing);
                _map.Remove(key);
            }

            var newNode = new LinkedListNode<CacheEntry>(new CacheEntry(key, value, safeBytes));
            _lru.AddFirst(newNode);
            _map[key] = newNode;
            _currentEstimatedBytes += safeBytes;

            while (_map.Count > MaxEntries || _currentEstimatedBytes > MaxEstimatedBytes)
            {
                LinkedListNode<CacheEntry>? tail = _lru.Last;
                if (tail is null)
                {
                    break;
                }

                _lru.RemoveLast();
                _map.Remove(tail.Value.Key);
                _currentEstimatedBytes -= tail.Value.EstimatedBytes;
                if (_onEvict is not null)
                {
                    evicted ??= [];
                    evicted.Add((tail.Value.Key, tail.Value.Value));
                }
            }
        }

        if (evicted is not null && _onEvict is not null)
        {
            foreach ((string k, TValue v) in evicted)
            {
                _onEvict(k, v);
            }
        }

        return true;
    }

    public bool Remove(string key)
    {
        if (string.IsNullOrEmpty(key))
        {
            return false;
        }

        TValue? removedValue = null;
        lock (_sync)
        {
            if (!_map.TryGetValue(key, out LinkedListNode<CacheEntry>? node))
            {
                return false;
            }

            _lru.Remove(node);
            _map.Remove(key);
            _currentEstimatedBytes -= node.Value.EstimatedBytes;
            removedValue = node.Value.Value;
        }

        if (removedValue is not null)
        {
            _onEvict?.Invoke(key, removedValue);
        }

        return true;
    }

    /// <summary>Invalidates all entries matching <paramref name="scopePrefix"/> and bumps the generation counter.</summary>
    public int InvalidateScope(string scopePrefix)
    {
        if (string.IsNullOrEmpty(scopePrefix))
        {
            return 0;
        }

        List<(string Key, TValue Value)> removed = [];
        lock (_sync)
        {
            Interlocked.Increment(ref _generation);
            LinkedListNode<CacheEntry>? current = _lru.First;
            while (current is not null)
            {
                LinkedListNode<CacheEntry>? next = current.Next;
                if (current.Value.Key.StartsWith(scopePrefix, StringComparison.Ordinal))
                {
                    _lru.Remove(current);
                    _map.Remove(current.Value.Key);
                    _currentEstimatedBytes -= current.Value.EstimatedBytes;
                    removed.Add((current.Value.Key, current.Value.Value));
                }

                current = next;
            }
        }

        if (_onEvict is not null)
        {
            foreach ((string k, TValue v) in removed)
            {
                _onEvict(k, v);
            }
        }

        return removed.Count;
    }

    /// <summary>Clears all cached entries and bumps the generation so in-flight decodes are discarded.</summary>
    public void Clear()
    {
        List<(string Key, TValue Value)>? removed = null;
        lock (_sync)
        {
            Interlocked.Increment(ref _generation);
            if (_onEvict is not null && _map.Count > 0)
            {
                removed = new List<(string, TValue)>(_map.Count);
                foreach (CacheEntry entry in _lru)
                {
                    removed.Add((entry.Key, entry.Value));
                }
            }

            _map.Clear();
            _lru.Clear();
            _currentEstimatedBytes = 0;
        }

        if (removed is not null && _onEvict is not null)
        {
            foreach ((string k, TValue v) in removed)
            {
                _onEvict(k, v);
            }
        }
    }
}

/// <summary>Classification of <see cref="MumboSessionStore"/> <c>PropertyChanged</c> notifications for WinUI 3 routing.</summary>
public enum SessionPropertyRoute
{
    /// <summary>High-frequency audio meter / mic-preview updates routed solely to leaf meter visuals.</summary>
    MeterLeafOnly = 0,

    /// <summary>Speaking-only transitions routed solely to speaking ring leaf visuals (no full UI or chat rebuild).</summary>
    SpeakingLeafOnly = 1,

    /// <summary>Participant list notification; caller checks structural revision to isolate speaking-only flips.</summary>
    ParticipantsDelta = 2,

    /// <summary>Per-channel participant dictionary notification; caller checks structural revision to isolate speaking-only flips.</summary>
    ParticipantsByChannelDelta = 3,

    /// <summary>Chat message history / append / edit update routed to <c>MessagesPane</c>.</summary>
    ChatMessages = 4,

    /// <summary>Read receipt watermark / cursor update routed strictly to in-place receipt refresh.</summary>
    ReadReceipts = 5,

    /// <summary>Ephemeral typing indicator update routed solely to the typing capsule.</summary>
    TypingIndicators = 6,

    /// <summary>Audio device list or quality preference sync routed solely to preferences controls.</summary>
    AudioDeviceSync = 7,

    /// <summary>Structural state change requiring <c>MainWindow.UpdateUi()</c>.</summary>
    FullUi = 8,

    /// <summary>Channel switch progress routed solely to the hairline progress bar and status capsule leaf updater.</summary>
    SwitchTransitionLeafOnly = 9,

    /// <summary>In-channel server RTT / tier updates routed solely to header latency leaf controls.</summary>
    LatencyLeafOnly = 10,
}

/// <summary>
/// Pure-C# routing classifier keeping high-frequency audio meters, mic previews, and speaking-only
/// participant transitions strictly off <c>MainWindow.UpdateUi()</c> and <c>MessagesPane</c>.
/// </summary>
public static class SessionPropertyRouter
{
    public static SessionPropertyRoute Classify(string? propertyName) => propertyName switch
    {
        nameof(MumboSessionStore.LocalAudioLevel)
            or nameof(MumboSessionStore.LocalInputMonitorLevel)
            or nameof(MumboSessionStore.LocalInputMonitorDbfs)
            or nameof(MumboSessionStore.VadLowerThreshold)
            or nameof(MumboSessionStore.VadUpperThreshold)
            or nameof(MumboSessionStore.LocalMicPreviewLevel)
            or nameof(MumboSessionStore.IsLocalMicPreviewActive) => SessionPropertyRoute.MeterLeafOnly,

        nameof(MumboSessionStore.IsLocalSpeaking) => SessionPropertyRoute.SpeakingLeafOnly,

        nameof(MumboSessionStore.Participants) => SessionPropertyRoute.ParticipantsDelta,

        nameof(MumboSessionStore.ParticipantsByChannel) => SessionPropertyRoute.ParticipantsByChannelDelta,

        "ChatMessages" => SessionPropertyRoute.ChatMessages,

        "ReadReceipts" => SessionPropertyRoute.ReadReceipts,

        "TypingIndicators" => SessionPropertyRoute.TypingIndicators,

        nameof(MumboSessionStore.InputDevices)
            or nameof(MumboSessionStore.OutputDevices)
            or nameof(MumboSessionStore.SelectedInputDeviceId)
            or nameof(MumboSessionStore.SelectedOutputDeviceId)
            or nameof(MumboSessionStore.AudioDeviceStatusMessage)
            or nameof(MumboSessionStore.LastAudioDeviceError)
            or nameof(MumboSessionStore.IsRefreshingAudioDevices)
            or nameof(MumboSessionStore.AudioQualityProfile)
            or nameof(MumboSessionStore.AudioBitrateBps)
            or nameof(MumboSessionStore.HiResAudioEnabled)
            or nameof(MumboSessionStore.AutoGainControlEnabled) => SessionPropertyRoute.AudioDeviceSync,

        nameof(MumboSessionStore.ChannelSwitchStatus) => SessionPropertyRoute.SwitchTransitionLeafOnly,

        nameof(MumboSessionStore.LatencyMs)
            or nameof(MumboSessionStore.ActiveLatencyTier) => SessionPropertyRoute.LatencyLeafOnly,

        _ => SessionPropertyRoute.FullUi,
    };

    /// <summary>Returns <see langword="true"/> for properties that must only ever update leaf meter, speaking, latency, or switch-progress controls.</summary>
    public static bool IsLeafOnlyProperty(string? propertyName) =>
        Classify(propertyName) is SessionPropertyRoute.MeterLeafOnly
            or SessionPropertyRoute.SpeakingLeafOnly
            or SessionPropertyRoute.LatencyLeafOnly
            or SessionPropertyRoute.SwitchTransitionLeafOnly;

    /// <summary>
    /// Compares two participant snapshots ignoring <see cref="ParticipantState.IsSpeaking"/> and <see cref="ParticipantState.AudioLevel"/>
    /// so speaking-only transitions can be isolated from structural join/leave/mute/deafen/rename/volume deltas.
    /// </summary>
    public static bool ParticipantListsStructurallyEqual(
        IReadOnlyList<ParticipantState> left,
        IReadOnlyList<ParticipantState> right)
    {
        if (left.Count != right.Count)
        {
            return false;
        }

        for (int i = 0; i < left.Count; i++)
        {
            if (!ParticipantStatesStructurallyEqual(left[i], right[i]))
            {
                return false;
            }
        }

        return true;
    }

    /// <summary>
    /// Compares two per-channel participant dictionaries ignoring <see cref="ParticipantState.IsSpeaking"/>
    /// and <see cref="ParticipantState.AudioLevel"/>.
    /// </summary>
    public static bool ParticipantDictionariesStructurallyEqual(
        IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> left,
        IReadOnlyDictionary<string, IReadOnlyList<ParticipantState>> right)
    {
        if (left.Count != right.Count)
        {
            return false;
        }

        foreach ((string key, IReadOnlyList<ParticipantState> leftItems) in left)
        {
            if (!right.TryGetValue(key, out IReadOnlyList<ParticipantState>? rightItems)
                || !ParticipantListsStructurallyEqual(leftItems, rightItems))
            {
                return false;
            }
        }

        return true;
    }

    private static bool ParticipantStatesStructurallyEqual(ParticipantState a, ParticipantState b) =>
        string.Equals(a.Identity, b.Identity, StringComparison.Ordinal)
        && string.Equals(a.DisplayName, b.DisplayName, StringComparison.Ordinal)
        && a.IsMuted == b.IsMuted
        && a.IsDeafened == b.IsDeafened
        && a.IsLocal == b.IsLocal
        && a.IsServerMuted == b.IsServerMuted
        && a.IsServerDeafened == b.IsServerDeafened
        && Math.Abs(a.LocalVolume - b.LocalVolume) <= 0.0005
        && a.IsLocalMuted == b.IsLocalMuted
        && string.Equals(a.AvatarUrl, b.AvatarUrl, StringComparison.Ordinal)
        && (a.AvatarBytes?.Length ?? 0) == (b.AvatarBytes?.Length ?? 0);
}
