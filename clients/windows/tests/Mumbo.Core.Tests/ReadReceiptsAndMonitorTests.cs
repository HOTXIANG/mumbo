using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class ReadReceiptsAndMonitorTests
{
    private const string JoinJwtA = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.sig-token-a";
    private const string JoinJwtB = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.sig-token-b";
    private const string LiveKitUrl = "ws://127.0.0.1:7880";

    private sealed class StubHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }

    private static HttpResponseMessage JsonResp<T>(HttpStatusCode status, T body) =>
        new(status)
        {
            Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json"),
        };

    [Fact]
    public void PeerReadReceiptAndSsePayload_OmitUnreadCount()
    {
        Assert.Null(typeof(PeerReadReceipt).GetProperty("UnreadCount"));
        Assert.Null(typeof(ReadCursorUpdatedPayload).GetProperty("UnreadCount"));

        var receipt = new PeerReadReceipt("bob", "msg-9", 9, "2026-12-26T00:00:00Z");
        string receiptJson = JsonSerializer.Serialize(receipt);
        Assert.DoesNotContain("unread_count", receiptJson, StringComparison.OrdinalIgnoreCase);

        var payload = new ReadCursorUpdatedPayload(
            Scope: "direct",
            Identity: "bob",
            LastReadMessageId: "msg-9",
            UpdatedAt: "2026-12-26T00:00:00Z",
            PeerIdentity: "alice",
            LastReadSeq: 9);
        string payloadJson = JsonSerializer.Serialize(payload);
        Assert.DoesNotContain("unread_count", payloadJson, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ReadReceiptPolicy_EnforcesFailClosedDmIsolationAndMonotonicity()
    {
        var validSelf = new ReadCursorUpdatedPayload("direct", "alice", "m2", "2026-12-26T00:00:00Z", PeerIdentity: "bob", LastReadSeq: 2);
        var validPeer = new ReadCursorUpdatedPayload("direct", "bob", "m3", "2026-12-26T00:00:00Z", PeerIdentity: "alice", LastReadSeq: 3);
        var thirdParty = new ReadCursorUpdatedPayload("direct", "carol", "m4", "2026-12-26T00:00:00Z", PeerIdentity: "dave", LastReadSeq: 4);
        var selfEqPeer = new ReadCursorUpdatedPayload("direct", "alice", "m5", "2026-12-26T00:00:00Z", PeerIdentity: "alice", LastReadSeq: 5);
        var missingPeer = new ReadCursorUpdatedPayload("direct", "alice", "m6", "2026-12-26T00:00:00Z", PeerIdentity: null, LastReadSeq: 6);
        var channelScope = new ReadCursorUpdatedPayload("channel", "alice", "m7", "2026-12-26T00:00:00Z", ChannelId: "root", LastReadSeq: 7);

        Assert.True(ReadReceiptPolicy.IsAuthorizedDirectEvent(validSelf, "alice"));
        Assert.True(ReadReceiptPolicy.IsAuthorizedDirectEvent(validPeer, "alice"));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectEvent(thirdParty, "alice"));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectEvent(selfEqPeer, "alice"));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectEvent(missingPeer, "alice"));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectEvent(validPeer, null));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectEvent(validPeer, "   "));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectEvent(channelScope, "alice"));

        Assert.True(ReadReceiptPolicy.ShouldAdvance(null, null, "m1", 1));
        Assert.True(ReadReceiptPolicy.ShouldAdvance("m1", 1, "m2", 2));
        Assert.False(ReadReceiptPolicy.ShouldAdvance("m2", 2, "m2", 2));
        Assert.False(ReadReceiptPolicy.ShouldAdvance("m3", 3, "m2", 2));
        Assert.False(ReadReceiptPolicy.ShouldAdvance("m10", 10, "m2", null));
        Assert.True(ReadReceiptPolicy.ShouldAdvance("m1", null, "m2", null));
        Assert.False(ReadReceiptPolicy.ShouldAdvance("m1", 1, "   ", null));
    }

    [Fact]
    public async Task SessionStore_RapidFireReadCursorMarks_CancelWithoutObjectDisposedException()
    {
        var unobserved = new List<Exception>();
        void Handler(object? _, UnobservedTaskExceptionEventArgs e)
        {
            string details = e.Exception.ToString();
            if (details.Contains("MumboSessionStore", StringComparison.Ordinal))
            {
                lock (unobserved)
                {
                    unobserved.Add(e.Exception);
                }
            }

            e.SetObserved();
        }

        TaskScheduler.UnobservedTaskException += Handler;
        try
        {
            var putCount = 0;
            var transport = new MockVoiceTransport();
            using var http = new HttpClient(new StubHandler((req, _) =>
            {
                string path = req.RequestUri!.AbsolutePath;
                if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
                if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ServerInfo("Test", "0.1", "1", LiveKitUrl, "root", 1)));
                if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse([new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-26T00:00:00Z")])));
                if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
                if (path == "/api/v1/channels/root/token") return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse(LiveKitUrl, JoinJwtA, "root", "mumbo-root", "alice", "Alice", "2026-12-27T00:00:00Z")));
                if (path == "/api/v1/channels/root/messages") return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse([], HasMore: false)));
                if (path == "/api/v1/channels/root/read-cursor")
                {
                    Interlocked.Increment(ref putCount);
                    return Task.FromResult(JsonResp(HttpStatusCode.OK, new ReadCursor("alice", "root", "m-50", 0, "2026-12-26T00:00:00Z", LastReadSeq: 50)));
                }

                if (path == "/api/v1/direct-messages/bob/read-cursor")
                {
                    Interlocked.Increment(ref putCount);
                    return Task.FromResult(JsonResp(HttpStatusCode.OK, new DirectReadCursorResponse("bob", new DirectReadCursor("alice", "bob", "dm-50", 0, 50, "2026-12-26T00:00:00Z"))));
                }

                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
            }));

            using var store = new MumboSessionStore(
                transport,
                clientFactory: url => new MumboApiClient(url, http),
                presencePollInterval: TimeSpan.FromMinutes(10));
            store.ReadCursorDebounceDelay = TimeSpan.FromMilliseconds(20);

            await store.ConnectAsync(new ServerBookmark("srv-1", "Test", "http://127.0.0.1:8080", "alice", "Alice"));
            await store.JoinChannelAsync("root");

            for (int i = 1; i <= 50; i++)
            {
                store.MarkChannelMessageRead("root", $"m-{i}", i);
                store.MarkDirectMessageRead("bob", $"dm-{i}", i);
            }

            await Task.Delay(120);
            await store.DisconnectAsync();
            GC.Collect();
            GC.WaitForPendingFinalizers();
            GC.Collect();

            lock (unobserved)
            {
                Assert.Empty(unobserved);
            }

            Assert.InRange(putCount, 1, 10);
        }
        finally
        {
            TaskScheduler.UnobservedTaskException -= Handler;
        }
    }

    [Theory]
    [InlineData(false)]
    [InlineData(true)]
    public async Task MarkChannelRead_AfterJoin_MarksPersistedHistoryRead(bool hasEarlierCursor)
    {
        using var http = new HttpClient(new StubHandler(async (req, ct) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, new ServerInfo("Test", "0.1", "1", LiveKitUrl, "root", 1));
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, new ChannelsResponse([new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-26T00:00:00Z")]));
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/channels/root/token") return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(LiveKitUrl, JoinJwtA, "root", "mumbo-root", "alice", "Alice", "2099-01-01T00:00:00Z"));
            if (path == "/api/v1/channels/root/messages" && req.Headers.Authorization is not null)
            {
                return JsonResp(HttpStatusCode.OK, new MessageListResponse(
                    [.. new[] { 3, 2, 1 }.Select(i => new MessageDto(
                        Id: $"m-{i}", Seq: i, ClientMsgId: $"c-{i}", Scope: "channel", SenderIdentity: "bob", Body: $"message {i}",
                        Format: "plain", CreatedAt: $"2026-12-26T00:0{i}:00Z", ChannelId: "root", SenderDisplayName: "Bob"))],
                    HasMore: false,
                    ReadCursor: hasEarlierCursor
                        ? new ReadCursor("alice", "root", "m-1", 2, "2026-12-26T00:01:00Z", LastReadSeq: 1)
                        : new ReadCursor("alice", "root", "", 3, "")));
            }

            if (path == "/api/v1/channels/root/read-cursor" && req.Method == HttpMethod.Put)
            {
                // Like the server: only a message it stored can be marked as read.
                string body = await req.Content!.ReadAsStringAsync(ct);
                return body.Contains("\"m-3\"", StringComparison.Ordinal)
                    ? JsonResp(HttpStatusCode.OK, new ReadCursor("alice", "root", "m-3", 0, "2026-12-26T00:04:00Z", LastReadSeq: 3))
                    : new HttpResponseMessage(HttpStatusCode.NotFound);
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        }));

        using var store = new MumboSessionStore(
            new MockVoiceTransport(),
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10));
        store.ReadCursorDebounceDelay = TimeSpan.Zero;
        await store.ConnectAsync(new ServerBookmark("srv-1", "Test", "http://127.0.0.1:8080", "alice", "Alice"));
        await store.JoinChannelAsync("root");
        await WaitUntil(() => store.GetChannelUnreadCount("root") > 0);
        Assert.True(store.GetChatMessages("root")[^1].IsSystem, "The local join notice is the newest entry.");

        store.MarkChannelRead("root");
        await WaitUntil(() => store.GetChannelUnreadCount("root") == 0);
        Assert.Equal(0, store.GetChannelUnreadCount("root"));

        static async Task WaitUntil(Func<bool> condition)
        {
            for (int i = 0; i < 100 && !condition(); i++)
            {
                await Task.Delay(20);
            }
        }
    }

    [Fact]
    public void CreateChannelRequestAndJoinTokenResponse_MatchOpenApiWithoutReadCursorFields()
    {
        Assert.Null(typeof(CreateChannelRequest).GetProperty("UnreadCount"));
        Assert.Null(typeof(CreateChannelRequest).GetProperty("LastReadMessageId"));
        Assert.Null(typeof(JoinTokenResponse).GetProperty("UnreadCount"));
        Assert.Null(typeof(JoinTokenResponse).GetProperty("LastReadMessageId"));

        string createJson = JsonSerializer.Serialize(new CreateChannelRequest("root", "General"));
        Assert.DoesNotContain("unread_count", createJson, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("last_read_message_id", createJson, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public void ReadReceiptPolicy_CountsDistinctNonSelfChannelReaders()
    {
        var cursors = new[]
        {
            new ReadCursor("alice", "root", "m10", 0, "2026-12-26T00:00:00Z", LastReadSeq: 10),
            new ReadCursor("bob", "root", "m10", 0, "2026-12-26T00:00:00Z", LastReadSeq: 10),
            new ReadCursor("bob", "root", "m12", 0, "2026-12-26T00:01:00Z", LastReadSeq: 12),
            new ReadCursor("carol", "root", "m8", 0, "2026-12-26T00:00:00Z", LastReadSeq: 8),
            new ReadCursor("dave", "root", "m9", 0, "2026-12-26T00:00:00Z", LastReadSeq: 9),
        };

        Assert.Equal(2, ReadReceiptPolicy.ChannelReaderCount(cursors, "m9", 9, excludingIdentity: "alice"));
        Assert.Equal(1, ReadReceiptPolicy.ChannelReaderCount(cursors, "m10", 10, excludingIdentity: "alice"));
        Assert.Equal(0, ReadReceiptPolicy.ChannelReaderCount(cursors, "m20", 20, excludingIdentity: "alice"));
    }

    [Fact]
    public void TryBuildServerEvent_PreservesMissingWireIdForDmFrames()
    {
        var data = new List<string>
        {
            """{"id":0,"timestamp":"2026-12-26T00:00:00Z","type":"read_cursor_updated","identity":"bob","read_cursor":{"scope":"direct","identity":"bob","peer_identity":"alice","last_read_message_id":"dm-5","last_read_seq":5,"updated_at":"2026-12-26T00:00:00Z"}}""",
        };

        bool ok = MumboApiClient.TryBuildServerEvent("read_cursor_updated", eventId: null, data, out ServerEvent? ev);
        Assert.True(ok);
        Assert.NotNull(ev);
        Assert.False(ev.HasWireEventId);
        Assert.Null(ev.Id);
        Assert.NotNull(ev.ReadCursor);
        Assert.Equal("direct", ev.ReadCursor.Scope);
        Assert.Equal("dm-5", ev.ReadCursor.LastReadMessageId);

        var chData = new List<string>
        {
            """{"id":42,"timestamp":"2026-12-26T00:00:00Z","type":"read_cursor_updated","channel_id":"root","identity":"bob","read_cursor":{"scope":"channel","identity":"bob","channel_id":"root","last_read_message_id":"m-42","last_read_seq":42,"updated_at":"2026-12-26T00:00:00Z"}}""",
        };

        bool chOk = MumboApiClient.TryBuildServerEvent("read_cursor_updated", eventId: "42", chData, out ServerEvent? chEv);
        Assert.True(chOk);
        Assert.NotNull(chEv);
        Assert.True(chEv.HasWireEventId);
        Assert.Equal(42UL, chEv.Id);
    }

    [Fact]
    public async Task ApiClient_ReadCursorAndSseRoutes_UseExactPathsAndHeaderOnlyBearerAuth()
    {
        var recorded = new List<(HttpMethod Method, Uri Uri, string? Auth, string? CacheControl)>();
        using var http = new HttpClient(new StubHandler((req, _) =>
        {
            recorded.Add((
                req.Method,
                req.RequestUri!,
                req.Headers.Authorization?.ToString(),
                req.Headers.CacheControl?.ToString()));

            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/channels")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse([
                    new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-26T00:00:00Z", UnreadCount: 3, LastReadMessageId: "m1"),
                ])));
            }

            if (path == "/api/v1/channels/root/read-cursor")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new ReadCursor("alice", "root", "m2", 0, "2026-12-26T00:00:00Z", LastReadSeq: 2)));
            }

            if (path == "/api/v1/channels/root/read-cursors")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelReadCursorsResponse("root", [
                    new ReadCursor("bob", "root", "m2", 0, "2026-12-26T00:00:00Z", LastReadSeq: 2),
                ], TotalReaders: 1)));
            }

            if (path == "/api/v1/direct-messages/bob/read-cursor")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new DirectReadCursorResponse(
                    PeerIdentity: "bob",
                    SelfCursor: new DirectReadCursor("alice", "bob", "dm-1", 0, 1, "2026-12-26T00:00:00Z"),
                    PeerCursor: new PeerReadReceipt("bob", "dm-2", 2, "2026-12-26T00:00:00Z"))));
            }

            if (path == "/api/v1/direct-messages/bob")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new DirectMessageListResponse(
                    Messages: [],
                    HasMore: false,
                    SelfCursor: new DirectReadCursor("alice", "bob", "dm-1", 2, 1, "2026-12-26T00:00:00Z"),
                    PeerCursor: new PeerReadReceipt("bob", "dm-2", 2, "2026-12-26T00:00:00Z"))));
            }

            if (path == "/api/v1/events")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(
                        "data: {\"id\":0,\"timestamp\":\"2026-12-26T00:00:00Z\",\"type\":\"read_cursor_updated\",\"identity\":\"bob\",\"read_cursor\":{\"scope\":\"direct\",\"identity\":\"bob\",\"peer_identity\":\"alice\",\"last_read_message_id\":\"dm-2\",\"last_read_seq\":2,\"updated_at\":\"2026-12-26T00:00:00Z\"}}\n\n",
                        Encoding.UTF8,
                        "text/event-stream"),
                });
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        IReadOnlyList<Channel> channels = await client.ListChannelsAsync(JoinJwtA);
        Assert.Equal(3, channels[0].UnreadCount);
        Assert.Equal("m1", channels[0].LastReadMessageId);

        _ = await client.GetChannelReadCursorAsync("root", JoinJwtA);
        _ = await client.PutChannelReadCursorAsync("root", new SetReadCursorRequest("m2"), JoinJwtA);
        ChannelReadCursorsResponse listRes = await client.GetChannelReadCursorsAsync("root", JoinJwtA);
        Assert.Equal(1, listRes.TotalReaders);

        DirectMessageListResponse dmList = await client.ListDirectMessagesAsync("bob", JoinJwtA);
        Assert.Equal(2, dmList.SelfCursor?.UnreadCount);
        Assert.Equal("dm-2", dmList.PeerCursor?.LastReadMessageId);

        _ = await client.GetDirectReadCursorAsync("bob", JoinJwtA);
        _ = await client.PutDirectReadCursorAsync("bob", new SetReadCursorRequest("dm-2"), JoinJwtA);

        var events = new List<ServerEvent>();
        await foreach (ServerEvent ev in client.StreamEventsAsync(lastEventId: "10", bearerToken: JoinJwtA))
        {
            events.Add(ev);
        }

        Assert.Single(events);
        Assert.False(events[0].HasWireEventId);

        // Verify NO query-string token and NO ?identity= anywhere!
        foreach ((_, Uri uri, string? auth, _) in recorded)
        {
            Assert.DoesNotContain("token=", uri.Query, StringComparison.OrdinalIgnoreCase);
            Assert.DoesNotContain("identity=", uri.Query, StringComparison.OrdinalIgnoreCase);
            Assert.Equal($"Bearer {JoinJwtA}", auth);
        }

        // Verify DM routes request Cache-Control: no-store.
        Assert.All(
            recorded.Where(r => r.Uri.AbsolutePath.StartsWith("/api/v1/direct-messages/", StringComparison.Ordinal)),
            r => Assert.Contains("no-store", r.CacheControl ?? string.Empty, StringComparison.OrdinalIgnoreCase));
    }

    [Fact]
    public async Task SessionStore_ClearsDmCursorsOnDisconnectAndGuardsEventSequence()
    {
        var transport = new MockVoiceTransport();
        var sseCalls = new List<string?>();
        int callCount = 0;

        using var http = new HttpClient(new StubHandler((req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            }

            if (path == "/api/v1/server")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new ServerInfo("Test", "0.1", "1", LiveKitUrl, "root", 1)));
            }

            if (path == "/api/v1/channels")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse([
                    new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-26T00:00:00Z"),
                ])));
            }

            if (path == "/api/v1/presence")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            }

            if (path == "/api/v1/channels/root/token")
            {
                callCount++;
                string jwt = callCount == 1 ? JoinJwtA : JoinJwtB;
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    LiveKitUrl, jwt, "root", "mumbo-root", "alice", "Alice", "2026-12-27T00:00:00Z")));
            }

            if (path == "/api/v1/channels/root/messages")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse([], HasMore: false)));
            }

            if (path == "/api/v1/direct-messages/bob/read-cursor")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new DirectReadCursorResponse(
                    PeerIdentity: "bob",
                    SelfCursor: new DirectReadCursor("alice", "bob", "dm-1", 1, 1, "2026-12-26T00:00:00Z"),
                    PeerCursor: new PeerReadReceipt("bob", "dm-2", 2, "2026-12-26T00:00:00Z"))));
            }

            if (path == "/api/v1/events")
            {
                sseCalls.Add(req.Headers.Authorization?.ToString());
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        using var store = new MumboSessionStore(
            transport,
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10));

        await store.ConnectAsync(new ServerBookmark("srv-1", "Test", "http://127.0.0.1:8080", "alice", "Alice"));
        await store.JoinChannelAsync("root");

        Assert.True(await store.RefreshDirectReadCursorAsync("bob"));
        Assert.Equal("dm-2", store.GetDirectPeerReceipt("bob")?.LastReadMessageId);
        Assert.True(store.IsDirectMessageReadByPeer("bob", "dm-1", 1));
        Assert.False(store.IsDirectMessageReadByPeer("bob", "dm-3", 3));

        ulong seqBefore = store.EventSequenceApplied;
        await store.HandleServerEventAsync(
            new ServerEvent(
                Id: 10,
                Type: "read_cursor_updated",
                ChannelId: "root",
                Identity: "bob",
                ReadCursor: new ReadCursorUpdatedPayload("channel", "bob", "m-10", "2026-12-26T00:00:00Z", ChannelId: "root", LastReadSeq: 10),
                HasWireEventId: true),
            uiContext: null,
            CancellationToken.None);
        Assert.Equal(seqBefore + 1, store.EventSequenceApplied);
        Assert.Equal(1, store.GetChannelReadReceiptCount("root", "m-10", 10));

        // Unauthorized third-party DM event must be ignored (fail closed).
        await store.HandleServerEventAsync(
            new ServerEvent(
                Id: null,
                Type: "read_cursor_updated",
                Identity: "carol",
                ReadCursor: new ReadCursorUpdatedPayload("direct", "carol", "dm-99", "2026-12-26T00:00:00Z", PeerIdentity: "dave", LastReadSeq: 99),
                HasWireEventId: false),
            uiContext: null,
            CancellationToken.None);
        Assert.Null(store.GetDirectPeerReceipt("carol"));
        Assert.Null(store.GetDirectPeerReceipt("dave"));

        ulong genBeforeDisconnect = store.SessionScopeGeneration;
        await store.DisconnectAsync();
        Assert.True(store.SessionScopeGeneration > genBeforeDisconnect);
        Assert.Null(store.GetDirectPeerReceipt("bob"));
        Assert.Equal(0, store.GetDirectUnreadCount("bob"));
        Assert.Empty(store.GetChannelReadCursors("root"));
    }

    [Fact]
    public void NativeVoiceSnapshot_ParsesMutedLocalInputMonitorWhileUplinkZero()
    {
        const string json = """
        {
          "state": "connected",
          "room_name": "mumbo-root",
          "channel_id": "root",
          "identity": "alice",
          "muted": true,
          "deafened": false,
          "transmitting": false,
          "ptt_active": false,
          "local_audio_level": 0.85,
          "local_input_monitor_level": 0.62,
          "local_input_monitor_dbfs": -22.8,
          "participants": [
            { "identity": "alice", "display_name": "Alice", "is_muted": true, "is_deafened": false, "is_speaking": false, "audio_level": 0.7 }
          ]
        }
        """;

        bool ok = NativeVoiceTransport.TryParseStateSnapshot(
            json,
            fallbackLocalIdentity: "alice",
            snapshot: out NativeVoiceTransport.NativeVoiceStateSnapshot? snapshot,
            transmitMode: TransmitMode.VoiceActivity);

        Assert.True(ok);
        Assert.NotNull(snapshot);
        Assert.Equal(0f, snapshot.LocalAudioLevel); // Strictly uplink-gated to 0.0 when muted!
        Assert.InRange(snapshot.LocalInputMonitorLevel, 0.61f, 0.63f);
        Assert.InRange(snapshot.LocalInputMonitorDbfs, -22.9f, -22.7f);
    }

    [Fact]
    public void NativeVoiceSnapshot_ZerosLocalInputMonitorWhenDisconnected()
    {
        const string json = """
        {
          "state": "disconnected",
          "muted": false,
          "deafened": false,
          "transmitting": false,
          "local_audio_level": 0.5,
          "local_input_monitor_level": 0.9,
          "local_input_monitor_dbfs": -6.0,
          "participants": []
        }
        """;

        bool ok = NativeVoiceTransport.TryParseStateSnapshot(
            json,
            fallbackLocalIdentity: "alice",
            snapshot: out NativeVoiceTransport.NativeVoiceStateSnapshot? snapshot,
            transmitMode: TransmitMode.VoiceActivity);

        Assert.True(ok);
        Assert.NotNull(snapshot);
        Assert.Equal(0f, snapshot.LocalAudioLevel);
        Assert.Equal(0f, snapshot.LocalInputMonitorLevel);
        Assert.Equal(Interop.MumboVoiceNative.MinMonitorDbfs, snapshot.LocalInputMonitorDbfs);
    }

    [Fact]
    public void EnrichedReadCursorDtos_AreBackwardCompatibleAndOmitUnreadCountOnPeerAndSse()
    {
        // Older server JSON omitting display_name, has_avatar, avatar_etag must still deserialize cleanly.
        const string legacyCursorJson = """
            {"identity":"bob","channel_id":"root","last_read_message_id":"m-1","unread_count":2,"updated_at":"2026-12-26T10:00:00Z"}
            """;
        ReadCursor? legacyCursor = JsonSerializer.Deserialize<ReadCursor>(legacyCursorJson);
        Assert.NotNull(legacyCursor);
        Assert.Null(legacyCursor.DisplayName);
        Assert.Null(legacyCursor.HasAvatar);
        Assert.Null(legacyCursor.AvatarETag);

        const string enrichedPeerJson = """
            {"identity":"maya","last_read_message_id":"dm-5","last_read_seq":5,"updated_at":"2026-12-26T10:05:00Z","display_name":"Maya","has_avatar":true,"avatar_etag":"abc123"}
            """;
        PeerReadReceipt? enrichedPeer = JsonSerializer.Deserialize<PeerReadReceipt>(enrichedPeerJson);
        Assert.NotNull(enrichedPeer);
        Assert.Equal("Maya", enrichedPeer.DisplayName);
        Assert.True(enrichedPeer.HasAvatar);
        Assert.Equal("abc123", enrichedPeer.AvatarETag);
        Assert.DoesNotContain("unread_count", JsonSerializer.Serialize(enrichedPeer), StringComparison.OrdinalIgnoreCase);

        var enrichedSse = new ReadCursorUpdatedPayload(
            Scope: "channel",
            Identity: "maya",
            LastReadMessageId: "m-5",
            UpdatedAt: "2026-12-26T10:05:00Z",
            ChannelId: "root",
            LastReadSeq: 5,
            DisplayName: "Maya",
            HasAvatar: true,
            AvatarETag: "abc123");
        string sseJson = JsonSerializer.Serialize(enrichedSse);
        Assert.DoesNotContain("unread_count", sseJson, StringComparison.OrdinalIgnoreCase);
        Assert.Contains("\"display_name\":\"Maya\"", sseJson, StringComparison.Ordinal);
        Assert.Contains("\"has_avatar\":true", sseJson, StringComparison.Ordinal);
        Assert.Contains("\"avatar_etag\":\"abc123\"", sseJson, StringComparison.Ordinal);
    }

    [Fact]
    public void ReadReceiptPolicy_FiveStepDisplayNameFallbackChainAndDeterministicSort()
    {
        var aliases = new Dictionary<string, string>(StringComparer.Ordinal) { ["u1"] = "Alias Maya" };
        var presence = new[]
        {
            new PresenceParticipant("u1", "Presence U1", "root", "mumbo-root", false, "2026-12-26T00:00:00Z"),
            new PresenceParticipant("u2", "Presence U2", "root", "mumbo-root", false, "2026-12-26T00:00:00Z"),
            new PresenceParticipant("u3", "Presence U3", "root", "mumbo-root", false, "2026-12-26T00:00:00Z"),
        };
        var history = new Dictionary<string, string>(StringComparer.Ordinal)
        {
            ["u3"] = "History U3",
            ["u4"] = "History U4",
        };

        // 1. Social alias wins over everything
        Assert.Equal("Alias Maya", ReadReceiptPolicy.ResolveReaderDisplayName("u1", "Cursor U1", aliases, presence, null, history));
        // 2. cursor.display_name wins over presence & history
        Assert.Equal("Cursor U2", ReadReceiptPolicy.ResolveReaderDisplayName("u2", "Cursor U2", aliases, presence, null, history));
        // 3. Live presence wins over history
        Assert.Equal("Presence U3", ReadReceiptPolicy.ResolveReaderDisplayName("u3", null, aliases, presence, null, history));
        // 4. History sender wins over raw identity
        Assert.Equal("History U4", ReadReceiptPolicy.ResolveReaderDisplayName("u4", "   ", aliases, presence, null, history));
        // 5. Raw identity fallback
        Assert.Equal("u5", ReadReceiptPolicy.ResolveReaderDisplayName("u5", null, aliases, presence, null, history));

        // Deterministic sort: updated_at DESC -> display_name ASC -> identity ASC
        var cursors = new[]
        {
            new ReadCursor("zoe", "root", "m-1", 0, "2026-12-26T10:00:00Z", LastReadSeq: 1, DisplayName: "Zoe"),
            new ReadCursor("alex-2", "root", "m-1", 0, "2026-12-26T10:05:00Z", LastReadSeq: 1, DisplayName: "Alex"),
            new ReadCursor("alex-1", "root", "m-1", 0, "2026-12-26T10:05:00Z", LastReadSeq: 1, DisplayName: "Alex"),
            new ReadCursor("maya", "root", "m-1", 0, "2026-12-26T10:05:00Z", LastReadSeq: 1, DisplayName: "Maya"),
            new ReadCursor("omar", "root", "m-1", 0, "2026-12-26T10:08:00Z", LastReadSeq: 1, DisplayName: "Omar"),
        };

        IReadOnlyList<MessageReader> sorted = ReadReceiptPolicy.ReadersForMessage(cursors, "m-1", 1);
        Assert.Equal(["omar", "alex-1", "alex-2", "maya", "zoe"], sorted.Select(r => r.Identity).ToArray());
    }

    [Fact]
    public void ReadReceiptPolicy_MergeReaderMetadata_IsNonRegressiveAndClearsEtagWhenHasAvatarFalse()
    {
        // Omitted incoming fields preserve existing metadata.
        MergedReaderMetadata kept = ReadReceiptPolicy.MergeReaderMetadata(
            existingDisplayName: "Maya",
            existingHasAvatar: true,
            existingAvatarETag: "etag-v1",
            incomingDisplayName: null,
            incomingHasAvatar: null,
            incomingAvatarETag: null);
        Assert.Equal("Maya", kept.DisplayName);
        Assert.True(kept.HasAvatar);
        Assert.Equal("etag-v1", kept.AvatarETag);

        // Explicitly setting has_avatar=false clears avatar_etag even if stale etag is passed.
        MergedReaderMetadata cleared = ReadReceiptPolicy.MergeReaderMetadata(
            existingDisplayName: "Maya",
            existingHasAvatar: true,
            existingAvatarETag: "etag-v1",
            incomingDisplayName: null,
            incomingHasAvatar: false,
            incomingAvatarETag: "stale-etag");
        Assert.Equal("Maya", cleared.DisplayName);
        Assert.False(cleared.HasAvatar);
        Assert.Null(cleared.AvatarETag);
    }

    [Fact]
    public void WatermarkPlacement_StackSlice_AndSummaries_MatchAppleBenchmark()
    {
        var baseTime = new DateTimeOffset(2026, 12, 26, 17, 30, 0, TimeSpan.Zero);
        var messages = new[]
        {
            new ChatMessage("m1", "root", "maya", "Maya", "Hello", baseTime, Seq: 1),
            new ChatMessage("sys", "root", "system", "System", "Joined", baseTime.AddSeconds(1), IsSystem: true, Seq: 0),
            new ChatMessage("m2", "root", "alice", "Alice", "Reply", baseTime.AddSeconds(5), Seq: 2),
            new ChatMessage("m3", "root", "alex", "Alex", "Sounds good", baseTime.AddSeconds(10), Seq: 3),
        };
        var cursors = new[]
        {
            // Maya authored m1, so her cursor at m1 must NOT place a watermark under her own message.
            new ReadCursor("maya", "root", "m1", 0, "2026-12-26T17:30:02Z", LastReadSeq: 1, DisplayName: "Maya"),
            // Kai read up to m1 (not authored by Kai) -> lands on m1.
            new ReadCursor("kai", "root", "m1", 0, "2026-12-26T17:30:04Z", LastReadSeq: 1, DisplayName: "Kai"),
            // Bob read up to m3 -> lands on m3.
            new ReadCursor("bob", "root", "m3", 0, "2026-12-26T17:31:00Z", LastReadSeq: 3, DisplayName: "Bob"),
            // Alex authored m3 -> lands on m2 (latest message Alex did NOT author).
            new ReadCursor("alex", "root", "m3", 0, "2026-12-26T17:31:05Z", LastReadSeq: 3, DisplayName: "Alex"),
            // Local sender excluded.
            new ReadCursor("alice", "root", "m3", 0, "2026-12-26T17:31:10Z", LastReadSeq: 3, DisplayName: "Alice"),
        };

        IReadOnlyDictionary<string, IReadOnlyList<MessageReader>> map =
            ReadReceiptPolicy.WatermarkReadersByMessage(messages, cursors, excludingIdentity: "alice");

        Assert.Equal(["kai"], map["m1"].Select(r => r.Identity).ToArray());
        Assert.Equal(["alex"], map["m2"].Select(r => r.Identity).ToArray());
        Assert.Equal(["bob"], map["m3"].Select(r => r.Identity).ToArray());
        Assert.False(map.ContainsKey("sys"));

        // Stack slicing: max 5 + +N overflow capsule
        IReadOnlyList<MessageReader> seven = Enumerable.Range(1, 7)
            .Select(i => new MessageReader($"u{i}", $"User{i}", false, null, null, null, "m3", 3))
            .ToArray();
        ReaderAvatarStackSlice slice = ReaderAvatarStackMetrics.Slice(seven);
        Assert.Equal(5, slice.Visible.Count);
        Assert.Equal(2, slice.OverflowCount);
        Assert.Equal(ReadReceiptUiTokens.MiniAvatarSize, 16.0);
        Assert.Equal(ReadReceiptUiTokens.MiniAvatarOverlap, -4.0);
        Assert.Equal(ReadReceiptUiTokens.MiniAvatarRingWidth, 1.5);
        Assert.Equal(ReadReceiptUiTokens.PopoverWidth, 280.0);
        Assert.Equal(ReadReceiptUiTokens.PopoverMaxHeight, 340.0);

        // Localized summaries (EN & zh-Hans)
        var en = System.Globalization.CultureInfo.GetCultureInfo("en-US");
        var zh = System.Globalization.CultureInfo.GetCultureInfo("zh-Hans");
        var one = new[] { new MessageReader("a", "Alice", null, null, null, null, "m1", 1) };
        var two = new[]
        {
            new MessageReader("a", "Alice", null, null, null, null, "m1", 1),
            new MessageReader("b", "Bob", null, null, null, null, "m1", 1),
        };
        var four = Enumerable.Range(1, 4)
            .Select(i => new MessageReader($"u{i}", i == 1 ? "Alice" : i == 2 ? "Bob" : $"U{i}", null, null, null, null, "m1", 1))
            .ToArray();

        Assert.Equal("Read by Alice", ReadReceiptPolicy.FormatReaderSummary(one, en));
        Assert.Equal("Read by Alice, Bob", ReadReceiptPolicy.FormatReaderSummary(two, en));
        Assert.Equal("Read by Alice, Bob +2", ReadReceiptPolicy.FormatReaderSummary(four, en));
        Assert.Equal("Alice 已读", ReadReceiptPolicy.FormatReaderSummary(one, zh));
        Assert.Equal("Alice、Bob 已读", ReadReceiptPolicy.FormatReaderSummary(two, zh));
        Assert.Equal("Alice、Bob 等 4 人已读", ReadReceiptPolicy.FormatReaderSummary(four, zh));

        // DM Read · HH:mm formatting & fallback when absent/unparseable
        Assert.Equal("Read · 17:42", ReadReceiptPolicy.FormatDirectReceiptLabel("2026-12-26T17:42:00Z", en, TimeZoneInfo.Utc));
        Assert.Equal("已读 · 17:42", ReadReceiptPolicy.FormatDirectReceiptLabel("2026-12-26T17:42:00Z", zh, TimeZoneInfo.Utc));
        Assert.Equal("Read", ReadReceiptPolicy.FormatDirectReceiptLabel(null, en, TimeZoneInfo.Utc));
        Assert.Equal("Read", ReadReceiptPolicy.FormatDirectReceiptLabel("not-a-timestamp", en, TimeZoneInfo.Utc));
        Assert.Equal("已读", ReadReceiptPolicy.FormatDirectReceiptLabel(null, zh, TimeZoneInfo.Utc));
    }

    [Fact]
    public void ReaderInspectorModel_ExcludesUnreadSectionForDmAndBuildsChannelUnreadList()
    {
        var msg = new ChatMessage("m-10", "root", "alice", "Alice", "Deck is live", DateTimeOffset.UtcNow, Seq: 10);
        var cursors = new[]
        {
            new ReadCursor("maya", "root", "m-10", 0, "2026-12-26T17:42:00Z", LastReadSeq: 10, DisplayName: "Maya"),
        };
        var channelParticipants = new[]
        {
            new ParticipantState("alice", "Alice", false, false, false, true),
            new ParticipantState("maya", "Maya", false, false, false, false),
            new ParticipantState("omar", "Omar", false, false, false, false),
            new ParticipantState("kai", "Kai", false, false, false, false),
        };

        ReaderInspectorModel channelModel = ReaderInspectorModel.Build(
            msg,
            isDirectMessage: false,
            channelReadCursors: cursors,
            channelParticipants: channelParticipants,
            localIdentity: "alice");
        Assert.False(channelModel.IsEmpty);
        Assert.Equal(["maya"], channelModel.Readers.Select(r => r.Identity).ToArray());
        Assert.Equal(["kai", "omar"], channelModel.UnreadParticipants.Select(u => u.Identity).ToArray());

        var dmReceipt = new PeerReadReceipt("maya", "m-10", 10, "2026-12-26T17:42:00Z", DisplayName: "Maya");
        ReaderInspectorModel dmModel = ReaderInspectorModel.Build(
            msg,
            isDirectMessage: true,
            directPeerReceipt: dmReceipt,
            channelParticipants: channelParticipants,
            localIdentity: "alice");
        Assert.True(dmModel.IsDirectMessage);
        Assert.Single(dmModel.Readers);
        Assert.Empty(dmModel.UnreadParticipants);

        ReaderInspectorModel emptyModel = ReaderInspectorModel.Build(msg, isDirectMessage: false, channelReadCursors: []);
        Assert.True(emptyModel.IsEmpty);
    }

    [Fact]
    public void AvatarFallbackStyle_AllSixColorsMeetWcagAaWithWhiteText()
    {
        Assert.Equal(6, AvatarFallbackStyle.Palette.Count);
        foreach ((byte r, byte g, byte b) color in AvatarFallbackStyle.Palette)
        {
            double ratio = WcagContrastHelper.ComputeContrastRatio((0xFF, 0xFF, 0xFF), color);
            Assert.True(ratio >= WcagContrastHelper.MinimumNormalTextRatio,
                $"Palette color #{color.r:X2}{color.g:X2}{color.b:X2} contrast {ratio:F2} < 4.5");
        }

        Assert.Equal(AvatarFallbackStyle.GetColorForSeed("maya"), AvatarFallbackStyle.GetColorForSeed("maya"));
        Assert.Equal("M", AvatarFallbackStyle.GetInitialCharacter("maya"));
        Assert.Equal("?", AvatarFallbackStyle.GetInitialCharacter("  ", ""));
    }

    [Fact]
    public async Task ApiClient_DownloadUserAvatar_UsesHeaderOnlyBearerAuthAndHandles304And404()
    {
        var captured = new List<(Uri Uri, string? Auth, string? IfNoneMatch)>();
        using var http = new HttpClient(new StubHandler((req, _) =>
        {
            captured.Add((req.RequestUri!, req.Headers.Authorization?.ToString(), req.Headers.IfNoneMatch.ToString()));
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/users/maya/avatar")
            {
                if (req.Headers.IfNoneMatch.ToString().Contains("etag-maya", StringComparison.Ordinal))
                {
                    var notMod = new HttpResponseMessage(HttpStatusCode.NotModified);
                    notMod.Headers.ETag = new System.Net.Http.Headers.EntityTagHeaderValue("\"etag-maya\"");
                    return Task.FromResult(notMod);
                }

                var ok = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent([0x89, 0x50, 0x4E, 0x47]),
                };
                ok.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("image/png");
                ok.Headers.ETag = new System.Net.Http.Headers.EntityTagHeaderValue("\"etag-maya\"");
                return Task.FromResult(ok);
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        var client = new MumboApiClient("http://127.0.0.1:8080", http);
        AttachmentDownloadResult? first = await client.DownloadUserAvatarAsync("maya", JoinJwtA);
        Assert.NotNull(first);
        Assert.False(first.IsNotModified);
        Assert.Equal("\"etag-maya\"", first.ETag);
        Assert.Equal(4, first.Data?.Length);

        AttachmentDownloadResult? second = await client.DownloadUserAvatarAsync("maya", JoinJwtA, ifNoneMatch: "etag-maya");
        Assert.NotNull(second);
        Assert.True(second.IsNotModified);

        AttachmentDownloadResult? missing = await client.DownloadUserAvatarAsync("nobody", JoinJwtA);
        Assert.Null(missing);

        Assert.All(captured, c =>
        {
            Assert.Equal($"Bearer {JoinJwtA}", c.Auth);
            Assert.DoesNotContain("token=", c.Uri.Query, StringComparison.OrdinalIgnoreCase);
        });
    }

    [Fact]
    public async Task SessionStore_PostJoinHydratesCursors_MergesMetadataNonRegressively_AndWipesAvatarCacheOnDisconnect()
    {
        var transport = new MockVoiceTransport();
        int readCursorFetches = 0;
        int dmCursorFetches = 0;
        int avatarFetches = 0;
        var cursorsHydrated = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var http = new HttpClient(new StubHandler((req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ServerInfo("Test", "0.1", "1", LiveKitUrl, "root", 1)));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse([new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-26T00:00:00Z")])));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/channels/root/token") return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse(LiveKitUrl, JoinJwtA, "root", "mumbo-root", "alice", "Alice", "2026-12-27T00:00:00Z")));
            if (path == "/api/v1/channels/root/messages") return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse([], HasMore: false)));
            if (path == "/api/v1/channels/root/read-cursors")
            {
                Interlocked.Increment(ref readCursorFetches);
                cursorsHydrated.TrySetResult();
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelReadCursorsResponse("root", [
                    new ReadCursor("maya", "root", "m-5", 0, "2026-12-26T17:40:00Z", LastReadSeq: 5, DisplayName: "Maya", HasAvatar: true, AvatarETag: "etag-1"),
                ], TotalReaders: 1)));
            }

            if (path == "/api/v1/direct-messages/maya/read-cursor")
            {
                Interlocked.Increment(ref dmCursorFetches);
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new DirectReadCursorResponse(
                    PeerIdentity: "maya",
                    SelfCursor: new DirectReadCursor("alice", "maya", "dm-1", 0, 1, "2026-12-26T17:39:00Z"),
                    PeerCursor: new PeerReadReceipt("maya", "dm-2", 2, "2026-12-26T17:41:00Z", DisplayName: "Maya", HasAvatar: true, AvatarETag: "etag-1"))));
            }

            if (path == "/api/v1/users/maya/avatar")
            {
                Interlocked.Increment(ref avatarFetches);
                if (req.Headers.IfNoneMatch.ToString().Contains("etag-1", StringComparison.Ordinal))
                {
                    var notMod = new HttpResponseMessage(HttpStatusCode.NotModified);
                    notMod.Headers.ETag = new System.Net.Http.Headers.EntityTagHeaderValue("\"etag-1\"");
                    return Task.FromResult(notMod);
                }

                var ok = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent([0x89, 0x50, 0x4E, 0x47]),
                };
                ok.Content.Headers.ContentType = new System.Net.Http.Headers.MediaTypeHeaderValue("image/png");
                ok.Headers.ETag = new System.Net.Http.Headers.EntityTagHeaderValue("\"etag-1\"");
                return Task.FromResult(ok);
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        }));

        using var store = new MumboSessionStore(
            transport,
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10));
        store.FocusedDirectPeerIdentity = "maya";

        await store.ConnectAsync(new ServerBookmark("srv-1", "Test", "http://127.0.0.1:8080", "alice", "Alice"));
        await store.JoinChannelAsync("root");

        await cursorsHydrated.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await Task.Delay(50);

        Assert.True(readCursorFetches >= 1);
        Assert.True(dmCursorFetches >= 1);

        IReadOnlyList<MessageReader> initialReaders = store.GetChannelReadersForMessage("root", "m-5", 5);
        Assert.Single(initialReaders);
        Assert.Equal("Maya", initialReaders[0].DisplayName);
        Assert.True(initialReaders[0].HasAvatar);
        Assert.Equal("etag-1", initialReaders[0].AvatarETag);

        // Partial SSE update omitting metadata must NOT clobber existing display_name / has_avatar / avatar_etag.
        await store.HandleServerEventAsync(
            new ServerEvent(
                Id: 20,
                Type: "read_cursor_updated",
                ChannelId: "root",
                Identity: "maya",
                ReadCursor: new ReadCursorUpdatedPayload("channel", "maya", "m-6", "2026-12-26T17:42:00Z", ChannelId: "root", LastReadSeq: 6),
                HasWireEventId: true),
            uiContext: null,
            CancellationToken.None);
        IReadOnlyList<MessageReader> afterPartial = store.GetChannelReadersForMessage("root", "m-6", 6);
        Assert.Single(afterPartial);
        Assert.Equal("Maya", afterPartial[0].DisplayName);
        Assert.True(afterPartial[0].HasAvatar);
        Assert.Equal("etag-1", afterPartial[0].AvatarETag);

        // SSE update with has_avatar=false must explicitly clear avatar_etag.
        await store.HandleServerEventAsync(
            new ServerEvent(
                Id: 21,
                Type: "read_cursor_updated",
                ChannelId: "root",
                Identity: "maya",
                ReadCursor: new ReadCursorUpdatedPayload("channel", "maya", "m-6", "2026-12-26T17:43:00Z", ChannelId: "root", LastReadSeq: 6, HasAvatar: false, AvatarETag: "stale-etag"),
                HasWireEventId: true),
            uiContext: null,
            CancellationToken.None);
        IReadOnlyList<MessageReader> afterClear = store.GetChannelReadersForMessage("root", "m-6", 6);
        Assert.False(afterClear[0].HasAvatar);
        Assert.Null(afterClear[0].AvatarETag);

        // SocialAliasProvider overrides cursor display_name (step 1 of 5-step fallback).
        store.SocialAliasProvider = id => id == "maya" ? "Bestie Maya" : null;
        Assert.Equal("Bestie Maya", store.GetChannelReadersForMessage("root", "m-6", 6)[0].DisplayName);

        // Avatar fetch caches on matching knownETag (zero extra network calls).
        byte[]? firstBytes = await store.LoadUserAvatarBytesAsync("maya", knownETag: "etag-1");
        Assert.Equal(4, firstBytes?.Length);
        Assert.Equal(1, avatarFetches);
        byte[]? cachedBytes = await store.LoadUserAvatarBytesAsync("maya", knownETag: "etag-1");
        Assert.Equal(4, cachedBytes?.Length);
        Assert.Equal(1, avatarFetches);

        // Disconnect clears avatar cache cleanly (reconnecting triggers fresh fetch).
        await store.DisconnectAsync();
        Assert.Null(await store.LoadUserAvatarBytesAsync("maya"));
    }
}
