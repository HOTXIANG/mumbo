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

    [Fact]
    public async Task ProbeHealthAsync_SendsNoCacheNoStoreAndZeroAuthHeaders()
    {
        var seen = new List<HttpRequestMessage>();
        using var http = new HttpClient(new StubHandler(req =>
        {
            seen.Add(req);
            return JsonResponse(HttpStatusCode.OK, """{"status":"ok"}""");
        }));

        var client = new MumboApiClient("https://demo.example.org/mumbo?token=secret#frag", http);
        HealthResponse health = await client.ProbeHealthAsync();

        Assert.Equal("ok", health.Status);
        Assert.Single(seen);
        Assert.Equal(HttpMethod.Get, seen[0].Method);
        Assert.Equal("https://demo.example.org/mumbo/healthz", seen[0].RequestUri!.AbsoluteUri);
        Assert.Null(seen[0].Headers.Authorization);
        Assert.True(seen[0].Headers.CacheControl?.NoCache == true);
        Assert.True(seen[0].Headers.CacheControl?.NoStore == true);
        Assert.Contains(seen[0].Headers.Accept, a => a.MediaType == "application/json");
        Assert.False(seen[0].Headers.Contains("Cookie"));

        // Verify ProbeHealthAsync rejects embedded userinfo URLs.
        var badClient = new MumboApiClient("https://user:pass@demo.example.org", http);
        await Assert.ThrowsAsync<InvalidOperationException>(() => badClient.ProbeHealthAsync());
        Assert.Single(seen);

        // Verify GetPublicStatusAsync primary and 404 fallback both send no-cache, no-store.
        var statusSeen = new List<HttpRequestMessage>();
        using var statusHttp = new HttpClient(new StubHandler(req =>
        {
            statusSeen.Add(req);
            return req.RequestUri!.AbsolutePath.EndsWith("/api/v1/status", StringComparison.Ordinal)
                ? JsonResponse(HttpStatusCode.NotFound, """{"error":{"code":"not_found","message":"missing"}}""")
                : JsonResponse(HttpStatusCode.OK, """{"status":"ok"}""");
        }));
        var statusClient = new MumboApiClient("https://legacy.example.org", statusHttp);
        _ = await statusClient.GetPublicStatusAsync();
        Assert.Equal(2, statusSeen.Count);
        Assert.All(statusSeen, req =>
        {
            Assert.True(req.Headers.CacheControl?.NoCache == true);
            Assert.True(req.Headers.CacheControl?.NoStore == true);
            Assert.Null(req.Headers.Authorization);
        });
    }

    [Fact]
    public async Task ProbeHealthAsync_EnforcesBoundedDefaultTimeout()
    {
        var defaultBoard = new ServerLatencyBoard();
        Assert.Equal(TimeSpan.FromMilliseconds(2500), defaultBoard.HealthTimeout);
        Assert.Equal(TimeSpan.FromSeconds(5), defaultBoard.RecoveryCooldown);

        var fastTimeoutBoard = new ServerLatencyBoard(
            statusProbe: (_, _) => Task.FromResult<PublicStatusResponse?>(null),
            healthProbe: (_, token) => Task.Delay(Timeout.Infinite, token),
            healthTimeout: TimeSpan.FromMilliseconds(20));

        ServerProbeResult result = await fastTimeoutBoard.ProbeHealthOneUrlAsync("https://slow.example.org");
        Assert.True(result.Failed);
    }

    [Fact]
    public async Task ProbeHealthAsync_DeduplicatesCanonicalUrlsAndPreservesCachedCounts()
    {
        int statusCalls = 0;
        int healthCalls = 0;
        var board = new ServerLatencyBoard(
            statusProbe: (_, _) =>
            {
                Interlocked.Increment(ref statusCalls);
                return Task.FromResult<PublicStatusResponse?>(new PublicStatusResponse(
                    "ok", "0.1.0", 2, true, "2026-12-28T09:00:00Z", ActiveUsers: 8, MaxUsers: 64));
            },
            healthProbe: (_, _) =>
            {
                Interlocked.Increment(ref healthCalls);
                return Task.CompletedTask;
            });

        ServerBookmark saved = Bookmark("bookmark:s1", "https://DEMO.Example.org:443/");
        ServerBookmark recent = Bookmark("recent:s1", "https://demo.example.org?ref=1");
        ServerBookmark quick = Bookmark("quick-connect", "https://demo.example.org/#top");

        await board.ProbeAsync([saved, recent, quick], refresh: false, (_, _) => { });
        Assert.Equal(1, statusCalls);
        Assert.Equal(8, board.GetResult(saved)!.ActiveUsers);
        Assert.Equal(64, board.GetResult(saved)!.MaxUsers);

        await board.ProbeHealthAsync([saved, recent, quick], (_, _) => { });
        Assert.Equal(1, healthCalls);
        Assert.Equal(1, statusCalls); // No recovery triggered on healthy server.

        foreach (ServerBookmark bm in new[] { saved, recent, quick })
        {
            ServerProbeResult r = board.GetResult(bm)!;
            Assert.False(r.Failed);
            Assert.Equal(8, r.ActiveUsers);
            Assert.Equal(64, r.MaxUsers);
        }
    }

    [Fact]
    public async Task ProbeHealthAsync_PreservesZeroAndNullCountsAndClearsOnFailure()
    {
        bool failHealth = false;
        var board = new ServerLatencyBoard(
            statusProbe: (url, _) => Task.FromResult<PublicStatusResponse?>(
                url.Contains("zero", StringComparison.Ordinal)
                    ? new PublicStatusResponse("ok", "0.1.0", 1, true, "2026-12-28T09:00:00Z", ActiveUsers: 0, MaxUsers: 16)
                    : new PublicStatusResponse("ok", "0.1.0", 1, true, "2026-12-28T09:00:00Z", ActiveUsers: null, MaxUsers: null)),
            healthProbe: (_, _) =>
                failHealth ? Task.FromException(new HttpRequestException("down")) : Task.CompletedTask);

        ServerBookmark zero = Bookmark("bookmark:zero", "https://zero.example.org");
        ServerBookmark omitted = Bookmark("bookmark:omitted", "https://omitted.example.org");

        await board.ProbeAsync([zero, omitted], refresh: false, (_, _) => { });
        await board.ProbeHealthAsync([zero, omitted], (_, _) => { });

        Assert.Equal(0, board.GetResult(zero)!.ActiveUsers);
        Assert.Equal(16, board.GetResult(zero)!.MaxUsers);
        Assert.Null(board.GetResult(omitted)!.ActiveUsers);
        Assert.Null(board.GetResult(omitted)!.MaxUsers);

        failHealth = true;
        await board.ProbeHealthAsync([zero], (_, _) => { });
        Assert.True(board.GetResult(zero)!.Failed);
        Assert.Null(board.GetResult(zero)!.ActiveUsers);
        Assert.Null(board.GetResult(zero)!.MaxUsers);
    }

    [Fact]
    public async Task ProbeHealthAsync_DoesNotDiscardConcurrentStatusRefresh()
    {
        var statusGate = new TaskCompletionSource<PublicStatusResponse?>();
        var board = new ServerLatencyBoard(
            statusProbe: (_, _) => statusGate.Task,
            healthProbe: (_, _) => Task.CompletedTask);
        ServerBookmark saved = Bookmark("bookmark:race", "https://race.example.org");

        Task statusTask = board.ProbeAsync([saved], refresh: true, (_, _) => { });
        await board.ProbeHealthAsync([saved], (_, _) => { });

        statusGate.SetResult(new PublicStatusResponse(
            "ok", "0.1.0", 1, true, "2026-12-28T09:00:00Z", ActiveUsers: 12, MaxUsers: 32));
        await statusTask;

        Assert.Equal(12, board.GetResult(saved)!.ActiveUsers);
        Assert.Equal(32, board.GetResult(saved)!.MaxUsers);
    }

    [Fact]
    public async Task ProbeHealthAsync_OfflineToOnlineRecoveryEnforcesCooldownAndDefersPending()
    {
        DateTimeOffset now = new(2026, 12, 28, 9, 0, 0, TimeSpan.Zero);
        bool healthUp = false;
        int statusCalls = 0;
        var board = new ServerLatencyBoard(
            statusProbe: (_, _) =>
            {
                statusCalls++;
                return Task.FromResult<PublicStatusResponse?>(new PublicStatusResponse(
                    "ok", "0.1.0", 1, true, "2026-12-28T09:00:00Z", ActiveUsers: statusCalls, MaxUsers: 32));
            },
            healthProbe: (_, _) =>
                healthUp ? Task.CompletedTask : Task.FromException(new HttpRequestException("offline")),
            recoveryCooldown: TimeSpan.FromSeconds(5),
            clock: () => now);

        ServerBookmark saved = Bookmark("bookmark:rec", "https://rec.example.org");

        // Initial offline tick.
        await board.ProbeHealthAsync([saved], (_, _) => { });
        Assert.True(board.GetResult(saved)!.Failed);
        Assert.Equal(0, statusCalls);

        // First recovery triggers immediate /api/v1/status refresh.
        now = now.AddSeconds(1);
        healthUp = true;
        await board.ProbeHealthAsync([saved], (_, _) => { });
        Assert.Equal(1, statusCalls);
        Assert.Equal(1, board.GetResult(saved)!.ActiveUsers);
        Assert.False(board.GetResult(saved)!.Failed);

        // Flaps offline then recovers 2 s later (inside 5 s cooldown) -> suppressed and deferred.
        now = now.AddSeconds(1);
        healthUp = false;
        await board.ProbeHealthAsync([saved], (_, _) => { });
        Assert.True(board.GetResult(saved)!.Failed);

        now = now.AddSeconds(1);
        healthUp = true;
        await board.ProbeHealthAsync([saved], (_, _) => { });
        Assert.Equal(1, statusCalls);
        Assert.False(board.GetResult(saved)!.Failed);
        Assert.Null(board.GetResult(saved)!.ActiveUsers);

        // Still inside 5 s cooldown at +4 s -> still suppressed.
        now = now.AddSeconds(2);
        await board.ProbeHealthAsync([saved], (_, _) => { });
        Assert.Equal(1, statusCalls);

        // At +5 s cooldown expiry, deferred recovery runs exactly once.
        now = now.AddSeconds(1);
        await board.ProbeHealthAsync([saved], (_, _) => { });
        Assert.Equal(2, statusCalls);
        Assert.Equal(2, board.GetResult(saved)!.ActiveUsers);
    }

    [Fact]
    public async Task ProbeHealthAsync_RecoveryHonors429BackoffAndKeepsHealthyRtt()
    {
        DateTimeOffset now = new(2026, 12, 28, 9, 0, 0, TimeSpan.Zero);
        int statusCalls = 0;
        var board = new ServerLatencyBoard(
            statusProbe: (_, _) =>
            {
                statusCalls++;
                if (statusCalls == 1)
                {
                    return Task.FromException<PublicStatusResponse?>(new MumboApiException(
                        HttpStatusCode.TooManyRequests,
                        "rate_limited",
                        "slow down",
                        TimeSpan.FromSeconds(30)));
                }

                return Task.FromResult<PublicStatusResponse?>(new PublicStatusResponse(
                    "ok", "0.1.0", 1, true, "2026-12-28T09:00:31Z", ActiveUsers: 5, MaxUsers: 16));
            },
            healthProbe: (_, _) => Task.CompletedTask,
            recoveryCooldown: TimeSpan.FromSeconds(5),
            clock: () => now);

        ServerBookmark saved = Bookmark("bookmark:rl", "https://rl.example.org");

        // /api/v1/status returns 429 (Retry-After: 30 s).
        await board.ProbeAsync([saved], refresh: true, (_, _) => { });
        Assert.Equal(1, statusCalls);
        Assert.True(board.GetResult(saved)!.Failed);

        // Health tick succeeds during 429 backoff: RTT updates to healthy, status is NOT called.
        now = now.AddSeconds(10);
        await board.ProbeHealthAsync([saved], (_, _) => { });
        Assert.Equal(1, statusCalls);
        Assert.False(board.GetResult(saved)!.Failed);

        // Once 30 s backoff expires, deferred recovery runs and populates counts.
        now = now.AddSeconds(21);
        await board.ProbeHealthAsync([saved], (_, _) => { });
        Assert.Equal(2, statusCalls);
        Assert.Equal(5, board.GetResult(saved)!.ActiveUsers);
    }

    [Fact]
    public async Task RunPeriodicHealthLoopAsync_IsStrictlySerialWaitAfterComplete()
    {
        int active = 0;
        int maxConcurrent = 0;
        int tickCount = 0;
        var firstProbeEntered = new TaskCompletionSource();
        var releaseFirstProbe = new TaskCompletionSource();
        var delayEntered = new TaskCompletionSource<int>();
        int delayCalls = 0;
        using var cts = new CancellationTokenSource();

        var board = new ServerLatencyBoard(
            statusProbe: (_, _) => Task.FromResult<PublicStatusResponse?>(null),
            healthProbe: async (_, _) =>
            {
                int current = Interlocked.Increment(ref active);
                int snapshot;
                do
                {
                    snapshot = maxConcurrent;
                }
                while (current > snapshot && Interlocked.CompareExchange(ref maxConcurrent, current, snapshot) != snapshot);

                int n = Interlocked.Increment(ref tickCount);
                if (n == 1)
                {
                    firstProbeEntered.SetResult();
                    await releaseFirstProbe.Task;
                }
                else
                {
                    cts.Cancel();
                }

                Interlocked.Decrement(ref active);
            });

        ServerBookmark saved = Bookmark("bookmark:serial", "https://serial.example.org");
        Task loop = board.RunPeriodicHealthLoopAsync(
            getTargets: () => [saved],
            onResult: (_, _) => { },
            interval: TimeSpan.FromSeconds(1),
            delay: (span, token) =>
            {
                Assert.Equal(TimeSpan.FromSeconds(1), span);
                int call = Interlocked.Increment(ref delayCalls);
                if (call == 1)
                {
                    delayEntered.SetResult(call);
                }

                token.ThrowIfCancellationRequested();
                return Task.CompletedTask;
            },
            delayFirst: false,
            cancellationToken: cts.Token);

        await firstProbeEntered.Task;
        Assert.Equal(0, delayCalls); // Delay MUST NOT be scheduled before tick 1 finishes.
        releaseFirstProbe.SetResult();
        await loop;

        Assert.Equal(1, maxConcurrent);
        Assert.Equal(2, tickCount);
        Assert.Equal(1, delayCalls);
    }

    [Fact]
    public async Task MumboSessionStore_InChannelLatencyLoop_IsSerialGenerationGuardedAndForegroundGated()
    {
        var transport = new StubVoiceTransport();
        var firstDelayEntered = new TaskCompletionSource();
        var releaseFirstDelay = new TaskCompletionSource();
        var secondDelayEntered = new TaskCompletionSource();
        var releaseSecondDelay = new TaskCompletionSource();
        var staleProbeEntered = new TaskCompletionSource();
        var releaseStaleProbe = new TaskCompletionSource<long>();
        var resumeProbeDone = new TaskCompletionSource();
        int delayCalls = 0;
        int probeCalls = 0;
        string? lastProbeBaseUrl = null;
        var changedProps = new List<string?>();

        using var http = new HttpClient(new StubHandler(req => req.RequestUri!.AbsolutePath switch
        {
            "/healthz" => JsonResponse(HttpStatusCode.OK, """{"status":"ok"}"""),
            "/api/v1/server" => JsonResponse(
                HttpStatusCode.OK,
                JsonSerializer.Serialize(new ServerInfo("Demo", "0.1.0", "1", "ws://localhost:7880", "root", 1))),
            "/api/v1/channels" => JsonResponse(
                HttpStatusCode.OK,
                JsonSerializer.Serialize(new ChannelsResponse([
                    new Channel("root", null, "Root", string.Empty, 0, 0, "mumbo-root", "2026-12-28T00:00:00Z"),
                ]))),
            "/api/v1/presence" => JsonResponse(HttpStatusCode.OK, """{"participants":[]}"""),
            "/api/v1/events" => JsonResponse(HttpStatusCode.NotFound, """{"error":{"code":"not_found","message":"no sse"}}"""),
            _ => JsonResponse(HttpStatusCode.NotFound, """{"error":{"code":"not_found","message":"missing"}}"""),
        }));

        using var session = new MumboSessionStore(
            transport,
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10),
            serverLatencyPollInterval: TimeSpan.FromSeconds(1),
            serverLatencyProbeTimeout: TimeSpan.FromSeconds(2),
            serverLatencyProbe: async (client, token) =>
            {
                lastProbeBaseUrl = client.BaseUri.AbsoluteUri;
                int n = Interlocked.Increment(ref probeCalls);
                if (n == 1)
                {
                    return 42;
                }

                if (n == 2)
                {
                    staleProbeEntered.SetResult();
                    return await releaseStaleProbe.Task.WaitAsync(token);
                }

                if (n == 3)
                {
                    resumeProbeDone.SetResult();
                    return 19;
                }

                token.ThrowIfCancellationRequested();
                return 17;
            },
            serverLatencyDelay: async (_, token) =>
            {
                int n = Interlocked.Increment(ref delayCalls);
                if (n == 1)
                {
                    firstDelayEntered.SetResult();
                    await releaseFirstDelay.Task.WaitAsync(token);
                    return;
                }

                if (n == 2)
                {
                    secondDelayEntered.SetResult();
                    await releaseSecondDelay.Task.WaitAsync(token);
                    return;
                }

                await Task.Delay(Timeout.Infinite, token);
            });

        session.PropertyChanged += (_, e) =>
        {
            lock (changedProps)
            {
                changedProps.Add(e.PropertyName);
            }
        };

        await session.ConnectAsync(Bookmark("srv-1", "https://one.example.org"));
        await firstDelayEntered.Task;
        lock (changedProps)
        {
            changedProps.Clear();
        }

        // Tick 1 completes with 42 ms and fires ONLY LatencyMs / ActiveLatencyTier.
        releaseFirstDelay.SetResult();
        await secondDelayEntered.Task;
        Assert.Equal(42, session.LatencyMs);
        Assert.Equal(LatencyTier.Good, session.ActiveLatencyTier);
        Assert.Equal("https://one.example.org/", lastProbeBaseUrl);
        lock (changedProps)
        {
            Assert.NotEmpty(changedProps);
            Assert.All(changedProps, prop => Assert.True(SessionPropertyRouter.IsLeafOnlyProperty(prop)));
        }

        // Start tick 2, then deactivate window while tick 2 is in flight -> late result must be ignored.
        releaseSecondDelay.SetResult();
        await staleProbeEntered.Task;
        session.SetForegroundActive(false);
        Assert.False(session.IsForegroundActive);
        releaseStaleProbe.TrySetResult(999);
        Assert.Equal(42, session.LatencyMs);

        // Reactivating window resumes immediately with a fresh /healthz probe.
        session.SetForegroundActive(true);
        Assert.True(session.IsForegroundActive);
        await resumeProbeDone.Task;
        await WaitForConditionAsync(() => session.LatencyMs == 19);

        // Disconnect stops polling and clears LatencyMs to null.
        await session.DisconnectAsync();
        Assert.Null(session.LatencyMs);
        int probesAfterDisconnect = probeCalls;
        session.SetForegroundActive(false);
        session.SetForegroundActive(true);
        Assert.Equal(probesAfterDisconnect, probeCalls);

        // Switching servers clears old session state cleanly and ignores prior server generation.
        await session.ConnectAsync(Bookmark("srv-2", "https://two.example.org"));
        Assert.NotNull(session.LatencyMs);
        await session.DisconnectAsync();
        Assert.Null(session.LatencyMs);
    }

    [Fact]
    public async Task MumboSessionStore_ServerSwitchDiscardsLateHealthProbeFromPreviousServer()
    {
        var transport = new StubVoiceTransport();
        var oldDelayEntered = new TaskCompletionSource();
        var releaseOldDelay = new TaskCompletionSource();
        var oldProbeEntered = new TaskCompletionSource();
        var releaseOldProbe = new TaskCompletionSource<long>();
        var newDelayEntered = new TaskCompletionSource();
        int delayCalls = 0;
        int probeCalls = 0;

        using var http = new HttpClient(new StubHandler(req => req.RequestUri!.AbsolutePath switch
        {
            "/healthz" => JsonResponse(HttpStatusCode.OK, """{"status":"ok"}"""),
            "/api/v1/server" => JsonResponse(
                HttpStatusCode.OK,
                JsonSerializer.Serialize(new ServerInfo("Demo", "0.1.0", "1", "ws://localhost:7880", "root", 1))),
            "/api/v1/channels" => JsonResponse(
                HttpStatusCode.OK,
                JsonSerializer.Serialize(new ChannelsResponse([
                    new Channel("root", null, "Root", string.Empty, 0, 0, "mumbo-root", "2026-12-28T00:00:00Z"),
                ]))),
            "/api/v1/presence" => JsonResponse(HttpStatusCode.OK, """{"participants":[]}"""),
            "/api/v1/events" => JsonResponse(HttpStatusCode.NotFound, """{"error":{"code":"not_found","message":"no sse"}}"""),
            _ => JsonResponse(HttpStatusCode.NotFound, """{"error":{"code":"not_found","message":"missing"}}"""),
        }));

        using var session = new MumboSessionStore(
            transport,
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10),
            serverLatencyPollInterval: TimeSpan.FromSeconds(1),
            serverLatencyProbeTimeout: TimeSpan.FromSeconds(2),
            serverLatencyProbe: async (client, token) =>
            {
                if (Interlocked.Increment(ref probeCalls) == 1 && client.BaseUri.Host == "one.example.org")
                {
                    oldProbeEntered.SetResult();
                    return await releaseOldProbe.Task.WaitAsync(token);
                }

                return 23;
            },
            serverLatencyDelay: async (_, token) =>
            {
                int n = Interlocked.Increment(ref delayCalls);
                if (n == 1)
                {
                    oldDelayEntered.SetResult();
                    await releaseOldDelay.Task.WaitAsync(token);
                    return;
                }

                newDelayEntered.TrySetResult();
                await Task.Delay(Timeout.Infinite, token);
            });

        await session.ConnectAsync(Bookmark("srv-1", "https://one.example.org"));
        await oldDelayEntered.Task;
        releaseOldDelay.SetResult();
        await oldProbeEntered.Task;

        // Switch to srv-2 while srv-1's probe is still in flight.
        Task switchTask = session.ConnectAsync(Bookmark("srv-2", "https://two.example.org"));
        // Even if srv-1's probe completes with a bogus high RTT concurrently with cancellation, it must be discarded.
        releaseOldProbe.TrySetResult(777);
        await switchTask;
        await newDelayEntered.Task;

        Assert.NotEqual(777, session.LatencyMs);
        Assert.NotNull(session.LatencyMs);
        await session.DisconnectAsync();
        Assert.Null(session.LatencyMs);
    }

    private static async Task WaitForConditionAsync(Func<bool> condition)
    {
        for (int i = 0; i < 100 && !condition(); i++)
        {
            await Task.Delay(5);
        }

        Assert.True(condition());
    }

    private sealed class StubVoiceTransport : IVoiceTransport
    {
        public VoiceConnectionState ConnectionState { get; set; } = VoiceConnectionState.Disconnected;
        public string? ActiveChannelId { get; set; }
        public string? ActiveRoomName { get; set; }
        public bool IsMuted { get; set; }
        public bool IsDeafened { get; set; }
        public bool IsTransmitting { get; set; }
        public IReadOnlyList<ParticipantState> Participants { get; set; } = [];
        public event EventHandler? StateChanged { add { } remove { } }
        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task DisconnectAsync(CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default) => Task.CompletedTask;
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
