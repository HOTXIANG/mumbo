namespace Mumbo.Core.Models;

/// <summary>Tracks a second tap across channel row replacements, as in ChannelTreeView.swift.</summary>
public sealed class ChannelTapTracker
{
    private string? _lastId;
    private long _lastTime;

    public bool ShouldJoin(string id, long timestampMs, long systemIntervalMs)
    {
        bool join = _lastId == id && timestampMs >= _lastTime
            && timestampMs - _lastTime <= Math.Clamp(systemIntervalMs, 250, 600);
        _lastId = join ? null : id;
        _lastTime = timestampMs;
        return join;
    }
}

/// <summary>Mirrors the Apple recent-server key and ten-entry limit independently of favourites.</summary>
public static class RecentServers
{
    public static IReadOnlyList<ServerBookmark> Update(
        IEnumerable<ServerBookmark> history, ServerBookmark server, bool remove = false)
    {
        var others = history.Where(item =>
            !string.Equals(item.BaseUrl.Trim(), server.BaseUrl.Trim(), StringComparison.OrdinalIgnoreCase)
            || item.Identity.Trim() != server.Identity.Trim());
        return (remove ? others : others.Prepend(server)).Take(10).ToArray();
    }
}
