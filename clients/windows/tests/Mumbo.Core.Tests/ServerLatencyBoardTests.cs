using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class ServerLatencyBoardTests
{
    private static ServerBookmark Bookmark(string id, string url) => new(id, id, url, "guest", "Guest");

    [Fact]
    public async Task ProbeAsync_ReportsReachableAndOfflineServersSeparately()
    {
        var board = new ServerLatencyBoard((url, _) =>
            url.Contains("down", StringComparison.Ordinal)
                ? Task.FromException(new HttpRequestException("refused"))
                : Task.CompletedTask);
        ServerBookmark up = Bookmark("a", "https://up.test");
        ServerBookmark down = Bookmark("b", "https://down.test");

        Assert.Null(board.GetResult(up));
        await board.ProbeAsync([up, down], refresh: false, (_, _) => { });

        Assert.True(board.GetResult(up)!.RttMs >= 0);
        Assert.False(board.GetResult(up)!.Failed);
        Assert.True(board.GetResult(down)!.Failed);
    }

    [Fact]
    public async Task ProbeAsync_SkipsKnownServersUnlessRefreshedOrMoved()
    {
        int calls = 0;
        var board = new ServerLatencyBoard((_, _) =>
        {
            calls++;
            return Task.CompletedTask;
        });
        ServerBookmark server = Bookmark("a", "https://one.test");

        await board.ProbeAsync([server], refresh: false, (_, _) => { });
        await board.ProbeAsync([server], refresh: false, (_, _) => { });
        Assert.Equal(1, calls);

        await board.ProbeAsync([server], refresh: true, (_, _) => { });
        Assert.Equal(2, calls);

        ServerBookmark moved = server with { BaseUrl = "https://two.test" };
        Assert.Null(board.GetResult(moved));
        await board.ProbeAsync([moved], refresh: false, (_, _) => { });
        Assert.Equal(3, calls);
    }

    [Fact]
    public async Task ProbeAsync_IgnoresAnOlderProbeThatFinishesLast()
    {
        var first = new TaskCompletionSource();
        int calls = 0;
        var board = new ServerLatencyBoard((_, _) => ++calls == 1 ? first.Task : Task.CompletedTask);
        ServerBookmark server = Bookmark("a", "https://one.test");
        int reported = 0;

        Task stale = board.ProbeAsync([server], refresh: false, (_, _) => reported++);
        await board.ProbeAsync([server], refresh: true, (_, _) => reported++);
        first.SetException(new HttpRequestException("late failure"));
        await stale;

        Assert.Equal(1, reported);
        Assert.False(board.GetResult(server)!.Failed);
    }

    [Fact]
    public async Task ProbeAsync_TreatsATimeoutAndABadAddressAsOffline()
    {
        var hanging = new ServerLatencyBoard(
            (_, token) => Task.Delay(Timeout.Infinite, token), TimeSpan.FromMilliseconds(20));
        ServerBookmark server = Bookmark("a", "https://slow.test");
        await hanging.ProbeAsync([server], refresh: false, (_, _) => { });
        Assert.True(hanging.GetResult(server)!.Failed);

        var real = new ServerLatencyBoard();
        ServerBookmark invalid = Bookmark("b", "not a url");
        await real.ProbeAsync([invalid], refresh: false, (_, _) => { });
        Assert.True(real.GetResult(invalid)!.Failed);
    }
}
