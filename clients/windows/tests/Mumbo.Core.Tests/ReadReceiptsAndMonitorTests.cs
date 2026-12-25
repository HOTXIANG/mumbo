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
}
