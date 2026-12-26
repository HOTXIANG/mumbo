using Mumbo.Core.Models;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class WorkspaceNavigationTests
{
    [Fact]
    public void DoubleClickRequiresTwoTapsOnSameChannelAndConsumesThePair()
    {
        var taps = new ChannelTapTracker();
        Assert.False(taps.ShouldJoin("root", 0, 500));
        Assert.False(taps.ShouldJoin("voice", 50, 500));
        Assert.True(taps.ShouldJoin("voice", 550, 500));
        Assert.False(taps.ShouldJoin("voice", 580, 500));
        Assert.False(taps.ShouldJoin("voice", 1200, 900));
        Assert.True(taps.ShouldJoin("voice", 1430, 100));
    }

    [Fact]
    public void RecentsUseAddressAndIdentityEvenWhenBookmarkIdsAreReused()
    {
        var first = new ServerBookmark("active", "Studio", "https://studio.test", "guest", "Guest");
        var second = first with { Identity = "another" };
        var updated = first with { BaseUrl = "https://STUDIO.test", DisplayName = "Updated" };
        var result = RecentServers.Update([second, first], updated);
        Assert.Equal(updated, result[0]);
        Assert.Equal(second, Assert.Single(RecentServers.Update(result, first, remove: true)));
        Assert.Equal(2, result.Count);
        Assert.Equal(10, RecentServers.Update(Enumerable.Range(1, 15)
            .Select(i => first with { Identity = $"guest-{i}" }), first).Count);
    }
}
