using System.Net;
using System.Text;
using System.Text.Json;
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

    [Fact]
    public void PublicStatusResponse_ParsesPopulatedZeroUnlimitedFullAndPrivacyOmitted()
    {
        const string populatedJson = """
            {
              "status": "ok",
              "version": "0.1.0",
              "channel_count": 3,
              "active_users": 8,
              "max_users": 64,
              "allow_anonymous": true,
              "server_loopback_enabled": true,
              "server_time": "2026-12-28T09:00:00Z"
            }
            """;
        PublicStatusResponse populated = JsonSerializer.Deserialize<PublicStatusResponse>(populatedJson)!;
        Assert.Equal("ok", populated.Status);
        Assert.Equal(8, populated.ActiveUsers);
        Assert.Equal(64, populated.MaxUsers);
        Assert.True(populated.ServerLoopbackEnabled);
        Assert.False(populated.IsFull);
        Assert.Equal("8/64", populated.FormattedUserCountLabel);

        const string zeroUnlimitedJson = """
            {
              "status": "ok",
              "version": "0.1.0",
              "channel_count": 1,
              "active_users": 0,
              "max_users": 0,
              "allow_anonymous": true,
              "server_time": "2026-12-28T09:00:00Z"
            }
            """;
        PublicStatusResponse zeroUnlimited = JsonSerializer.Deserialize<PublicStatusResponse>(zeroUnlimitedJson)!;
        Assert.Equal(0, zeroUnlimited.ActiveUsers);
        Assert.Equal(0, zeroUnlimited.MaxUsers);
        Assert.False(zeroUnlimited.IsFull);
        Assert.Equal("0", zeroUnlimited.FormattedUserCountLabel);

        const string fullJson = """
            {
              "status": "ok",
              "version": "0.1.0",
              "channel_count": 2,
              "active_users": 4,
              "max_users": 4,
              "allow_anonymous": false,
              "server_time": "2026-12-28T09:00:00Z"
            }
            """;
        PublicStatusResponse full = JsonSerializer.Deserialize<PublicStatusResponse>(fullJson)!;
        Assert.True(full.IsFull);
        Assert.Equal("4/4", full.FormattedUserCountLabel);

        const string omittedJson = """
            {
              "status": "degraded",
              "version": "0.1.0",
              "channel_count": 2,
              "allow_anonymous": true,
              "server_time": "2026-12-28T09:00:00Z"
            }
            """;
        PublicStatusResponse omitted = JsonSerializer.Deserialize<PublicStatusResponse>(omittedJson)!;
        Assert.Null(omitted.ActiveUsers);
        Assert.Null(omitted.MaxUsers);
        Assert.Null(omitted.ServerLoopbackEnabled);
        Assert.False(omitted.IsFull);
        Assert.Null(omitted.FormattedUserCountLabel);

        const string nullCountsJson = """
            {
              "status": "ok",
              "version": "0.1.0",
              "channel_count": 2,
              "active_users": null,
              "max_users": 16,
              "allow_anonymous": true,
              "server_time": "2026-12-28T09:00:00Z"
            }
            """;
        PublicStatusResponse nullCounts = JsonSerializer.Deserialize<PublicStatusResponse>(nullCountsJson)!;
        Assert.Null(nullCounts.ActiveUsers);
        Assert.Equal(16, nullCounts.MaxUsers);
        Assert.False(nullCounts.IsFull);
        Assert.Null(nullCounts.FormattedUserCountLabel);
    }

    [Fact]
    public void FormatServerUserCountLabel_AndIsServerFull_PreserveZeroAndNullRules()
    {
        Assert.Null(WorkspaceFormatting.FormatServerUserCountLabel(null, null));
        Assert.Null(WorkspaceFormatting.FormatServerUserCountLabel(null, 64));
        Assert.Equal("0", WorkspaceFormatting.FormatServerUserCountLabel(0, 0));
        Assert.Equal("0", WorkspaceFormatting.FormatServerUserCountLabel(0, null));
        Assert.Equal("0/64", WorkspaceFormatting.FormatServerUserCountLabel(0, 64));
        Assert.Equal("3", WorkspaceFormatting.FormatServerUserCountLabel(3, 0));
        Assert.Equal("4/4", WorkspaceFormatting.FormatServerUserCountLabel(4, 4));

        Assert.Null(WorkspaceFormatting.FormatServerUserCountAccessibilityLabel(null, 64));
        Assert.Equal("0 online", WorkspaceFormatting.FormatServerUserCountAccessibilityLabel(0, 0));
        Assert.Equal("8 online", WorkspaceFormatting.FormatServerUserCountAccessibilityLabel(8, null));
        Assert.Equal("4 of 4 online", WorkspaceFormatting.FormatServerUserCountAccessibilityLabel(4, 4));

        Assert.False(WorkspaceFormatting.IsServerFull(null, 4));
        Assert.False(WorkspaceFormatting.IsServerFull(4, null));
        Assert.False(WorkspaceFormatting.IsServerFull(4, 0));
        Assert.False(WorkspaceFormatting.IsServerFull(3, 4));
        Assert.True(WorkspaceFormatting.IsServerFull(4, 4));
        Assert.True(WorkspaceFormatting.IsServerFull(5, 4));

        // Channel-row pill formatter remains unchanged.
        Assert.Equal(string.Empty, WorkspaceFormatting.FormatUserCountPill(0, 0));
    }

    [Fact]
    public async Task GetPublicStatusAsync_SendsNoAuthAndNoStoreHeader()
    {
        var seen = new List<HttpRequestMessage>();
        using var http = new HttpClient(new StubHandler(req =>
        {
            seen.Add(req);
            return JsonResponse(HttpStatusCode.OK, """
                {
                  "status": "ok",
                  "version": "0.2.0",
                  "channel_count": 4,
                  "active_users": 0,
                  "max_users": 0,
                  "allow_anonymous": true,
                  "server_time": "2026-12-28T09:00:00Z"
                }
                """);
        }));

        var client = new MumboApiClient("https://demo.example.org/mumbo?token=ignored#frag", http);
        PublicStatusResponse status = await client.GetPublicStatusAsync();

        Assert.Single(seen);
        Assert.Equal(HttpMethod.Get, seen[0].Method);
        Assert.Equal("https://demo.example.org/mumbo/api/v1/status", seen[0].RequestUri!.AbsoluteUri);
        Assert.Null(seen[0].Headers.Authorization);
        Assert.True(seen[0].Headers.CacheControl?.NoStore == true);
        Assert.Equal(0, status.ActiveUsers);
        Assert.Equal(0, status.MaxUsers);
    }

    [Fact]
    public async Task GetPublicStatusAsync_FallsBackToHealthzStrictlyOn404()
    {
        var paths = new List<string>();
        using var http404 = new HttpClient(new StubHandler(req =>
        {
            paths.Add(req.RequestUri!.AbsoluteUri);
            Assert.Null(req.Headers.Authorization);
            Assert.True(req.Headers.CacheControl?.NoStore == true);
            if (req.RequestUri.AbsolutePath.EndsWith("/api/v1/status", StringComparison.Ordinal))
            {
                return JsonResponse(HttpStatusCode.NotFound, """{"error":{"code":"not_found","message":"missing"}}""");
            }

            return JsonResponse(HttpStatusCode.OK, """{"status":"ok"}""");
        }));

        var client404 = new MumboApiClient("https://legacy.example.org?secret=nope#x", http404);
        PublicStatusResponse fallback = await client404.GetPublicStatusAsync();

        Assert.Equal(
            ["https://legacy.example.org/api/v1/status", "https://legacy.example.org/healthz"],
            paths);
        Assert.Equal("ok", fallback.Status);
        Assert.Null(fallback.ActiveUsers);
        Assert.Null(fallback.MaxUsers);
        Assert.Null(fallback.FormattedUserCountLabel);

        // Non-404 errors must NOT fall back to /healthz.
        int serverErrorCalls = 0;
        using var http500 = new HttpClient(new StubHandler(_ =>
        {
            serverErrorCalls++;
            return JsonResponse(HttpStatusCode.InternalServerError, """{"error":{"code":"boom","message":"down"}}""");
        }));

        var client500 = new MumboApiClient("https://broken.example.org", http500);
        MumboApiException ex500 = await Assert.ThrowsAsync<MumboApiException>(() => client500.GetPublicStatusAsync());
        Assert.Equal(HttpStatusCode.InternalServerError, ex500.StatusCode);
        Assert.Equal(1, serverErrorCalls);
    }

    [Fact]
    public async Task GetPublicStatusAsync_Surfaces429WithRetryAfterWithoutRetrying()
    {
        int calls = 0;
        using var http = new HttpClient(new StubHandler(_ =>
        {
            calls++;
            HttpResponseMessage resp = JsonResponse(
                HttpStatusCode.TooManyRequests,
                """{"error":{"code":"rate_limited","message":"too many requests"}}""");
            resp.Headers.RetryAfter = new System.Net.Http.Headers.RetryConditionHeaderValue(TimeSpan.FromSeconds(42));
            return resp;
        }));

        var client = new MumboApiClient("https://busy.example.org", http);
        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(() => client.GetPublicStatusAsync());

        Assert.Equal(1, calls);
        Assert.Equal(HttpStatusCode.TooManyRequests, ex.StatusCode);
        Assert.Equal(TimeSpan.FromSeconds(42), ex.RetryAfter);
    }

    [Fact]
    public async Task ProbeAsync_DeduplicatesCanonicalUrlsAndPropagatesCountsAndFullState()
    {
        int calls = 0;
        var board = new ServerLatencyBoard((url, _) =>
        {
            Interlocked.Increment(ref calls);
            return Task.FromResult<PublicStatusResponse?>(new PublicStatusResponse(
                Status: "ok",
                Version: "0.1.0",
                ChannelCount: 2,
                AllowAnonymous: true,
                ServerTime: "2026-12-28T09:00:00Z",
                ActiveUsers: 16,
                MaxUsers: 16));
        });

        ServerBookmark saved = Bookmark("bookmark:srv-1", "https://DEMO.Example.org:443/");
        ServerBookmark recent = Bookmark("recent:srv-1", "https://demo.example.org?ref=1#top");
        var seenIds = new List<string>();

        await board.ProbeAsync([saved, recent], refresh: false, (bm, res) =>
        {
            lock (seenIds)
            {
                seenIds.Add(bm.Id);
            }

            Assert.Equal(16, res.ActiveUsers);
            Assert.Equal(16, res.MaxUsers);
            Assert.True(res.IsFull);
        });

        Assert.Equal(1, calls);
        Assert.Equal(2, seenIds.Count);
        Assert.Equal(16, board.GetResult(saved)!.ActiveUsers);
        Assert.Equal(16, board.GetResult(recent)!.ActiveUsers);
        Assert.True(board.GetResult(saved)!.IsFull);
    }

    [Fact]
    public async Task ProbeAsync_Enforces429BackoffAndRecoversAfterExpiry()
    {
        DateTimeOffset now = new(2026, 12, 28, 9, 0, 0, TimeSpan.Zero);
        int calls = 0;
        var board = new ServerLatencyBoard(
            (_, _) =>
            {
                calls++;
                if (calls == 1)
                {
                    return Task.FromException<PublicStatusResponse?>(new MumboApiException(
                        HttpStatusCode.TooManyRequests,
                        "rate_limited",
                        "slow down",
                        TimeSpan.FromSeconds(30)));
                }

                return Task.FromResult<PublicStatusResponse?>(new PublicStatusResponse(
                    Status: "ok",
                    Version: "0.1.0",
                    ChannelCount: 1,
                    AllowAnonymous: true,
                    ServerTime: "2026-12-28T09:00:31Z",
                    ActiveUsers: 0,
                    MaxUsers: 0));
            },
            clock: () => now);

        ServerBookmark server = Bookmark("bookmark:busy", "https://busy.example.org");

        await board.ProbeAsync([server], refresh: true, (_, _) => { });
        Assert.Equal(1, calls);
        Assert.True(board.GetResult(server)!.Failed);

        // Inside the 30 s backoff window, refresh must not hit the server again.
        now = now.AddSeconds(10);
        await board.ProbeAsync([server], refresh: true, (_, _) => { });
        Assert.Equal(1, calls);

        // After the window expires, the probe resumes and keeps 0 distinct from null.
        now = now.AddSeconds(21);
        await board.ProbeAsync([server], refresh: true, (_, _) => { });
        Assert.Equal(2, calls);
        ServerProbeResult result = board.GetResult(server)!;
        Assert.False(result.Failed);
        Assert.Equal(0, result.ActiveUsers);
        Assert.Equal(0, result.MaxUsers);
        Assert.False(result.IsFull);
    }

    [Fact]
    public async Task ProbeOneUrlAsync_HandlesZeroVsNullAndRejectsUserInfoUrls()
    {
        int calls = 0;
        var board = new ServerLatencyBoard((url, _) =>
        {
            calls++;
            return Task.FromResult<PublicStatusResponse?>(
                url.Contains("private", StringComparison.Ordinal)
                    ? new PublicStatusResponse("ok", "0.1.0", 1, true, "2026-12-28T09:00:00Z", null, null)
                    : new PublicStatusResponse("ok", "0.1.0", 1, true, "2026-12-28T09:00:00Z", 0, 0));
        });

        ServerProbeResult badCreds = await board.ProbeOneUrlAsync("https://user:pass@example.org");
        Assert.True(badCreds.Failed);
        Assert.Equal(0, calls);

        ServerProbeResult privateResult = await board.ProbeOneUrlAsync("https://private.example.org");
        Assert.False(privateResult.Failed);
        Assert.Null(privateResult.ActiveUsers);

        ServerProbeResult zeroResult = await board.ProbeOneUrlAsync("https://zero.example.org");
        Assert.False(zeroResult.Failed);
        Assert.Equal(0, zeroResult.ActiveUsers);
    }

    [Theory]
    [InlineData("HTTPS://Demo.Example.ORG:443/", "https://demo.example.org")]
    [InlineData("http://127.0.0.1:80/", "http://127.0.0.1")]
    [InlineData("https://example.org:8443/mumbo/?a=1#frag", "https://example.org:8443/mumbo")]
    [InlineData("http://[::1]:8080/", "http://[::1]:8080")]
    [InlineData("http://[::1]:80/", "http://[::1]")]
    public void TryNormalizeProbeBaseUrl_NormalizesValidUrls(string input, string expected)
    {
        Assert.True(ServerLatencyBoard.TryNormalizeProbeBaseUrl(input, out string? actual));
        Assert.Equal(expected, actual);
    }

    [Theory]
    [InlineData("")]
    [InlineData("ftp://example.org")]
    [InlineData("https://user:pass@example.org")]
    [InlineData("https://example.org:0")]
    [InlineData("https://example.org\\evil")]
    public void TryNormalizeProbeBaseUrl_RejectsUnsafeOrInvalidUrls(string input)
    {
        Assert.False(ServerLatencyBoard.TryNormalizeProbeBaseUrl(input, out _));
    }

    [Fact]
    public async Task ProbeAsync_DedupGroupRespectsPerTargetGenerationGuard()
    {
        var first = new TaskCompletionSource<PublicStatusResponse?>();
        int callCount = 0;
        var board = new ServerLatencyBoard((_, _) =>
            Interlocked.Increment(ref callCount) == 1
                ? first.Task
                : Task.FromResult<PublicStatusResponse?>(new PublicStatusResponse(
                    "ok", "0.1.0", 1, true, "2026-12-28T09:00:00Z", 5, 10)));

        ServerBookmark saved = Bookmark("bookmark:a", "https://shared.example.org");
        ServerBookmark recent = Bookmark("recent:a", "https://shared.example.org/");
        var callbacks = new List<(string Id, int? Active)>();

        Task staleGroup = board.ProbeAsync([saved, recent], refresh: false, (bm, res) =>
        {
            lock (callbacks)
            {
                callbacks.Add((bm.Id, res.ActiveUsers));
            }
        });

        await board.ProbeAsync([saved], refresh: true, (bm, res) =>
        {
            lock (callbacks)
            {
                callbacks.Add((bm.Id, res.ActiveUsers));
            }
        });

        first.SetException(new HttpRequestException("stale error"));
        await staleGroup;

        // `saved` must retain the newer 5/10 result; `recent` gets the stale group's failure.
        Assert.Equal(2, callCount);
        Assert.Equal(5, board.GetResult(saved)!.ActiveUsers);
        Assert.False(board.GetResult(saved)!.Failed);
        Assert.True(board.GetResult(recent)!.Failed);
        Assert.Single(callbacks, c => c.Id == saved.Id && c.Active == 5);
        Assert.DoesNotContain(callbacks, c => c.Id == saved.Id && c.Active is null);
        Assert.Single(callbacks, c => c.Id == recent.Id && c.Active is null);
    }

    private sealed class StubHandler(Func<HttpRequestMessage, HttpResponseMessage> responder) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            Task.FromResult(responder(request));
    }

    private static HttpResponseMessage JsonResponse(HttpStatusCode statusCode, string json) =>
        new(statusCode)
        {
            Content = new StringContent(json, Encoding.UTF8, "application/json"),
        };
}
