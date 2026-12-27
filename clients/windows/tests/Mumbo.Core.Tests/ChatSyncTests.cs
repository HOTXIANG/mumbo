using System.Collections.Concurrent;
using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class ChatSyncTests
{
    private const string Att1 = "att_0123456789abcdef0123456789abcdef";
    private const string Att2 = "att_fedcba9876543210fedcba9876543210";
    private const string TestJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.chat-sync-sig";
    private const string LiveKitUrl = "ws://127.0.0.1:7880";

    private sealed class StubHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }

    private sealed class FakeVoiceTransport : IVoiceTransport
    {
        public VoiceConnectionState ConnectionState { get; private set; } = VoiceConnectionState.Disconnected;
        public string? ActiveChannelId { get; private set; }
        public string? ActiveRoomName { get; private set; }
        public bool IsMuted { get; private set; }
        public bool IsDeafened { get; private set; }
        public bool IsTransmitting { get; private set; }
        public IReadOnlyList<ParticipantState> Participants { get; private set; } = [];
        public event EventHandler? StateChanged;

        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
        {
            ConnectionState = VoiceConnectionState.Connected;
            ActiveChannelId = token.ChannelId;
            ActiveRoomName = token.RoomName;
            Participants =
            [
                new ParticipantState(token.Identity, token.DisplayName, false, IsMuted, IsDeafened, IsLocal: true),
            ];
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task DisconnectAsync(CancellationToken cancellationToken = default)
        {
            ConnectionState = VoiceConnectionState.Disconnected;
            ActiveChannelId = null;
            ActiveRoomName = null;
            IsTransmitting = false;
            Participants = [];
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default)
        {
            IsMuted = muted;
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default)
        {
            IsDeafened = deafened;
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default)
        {
            IsTransmitting = transmitting;
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }
    }

    private sealed class RecordingSyncContext : SynchronizationContext
    {
        public ConcurrentQueue<Action> Posted { get; } = new();

        public override void Post(SendOrPostCallback d, object? state) =>
            Posted.Enqueue(() => d(state));

        public void Drain()
        {
            while (Posted.TryDequeue(out Action? action))
            {
                action();
            }
        }
    }

    private static HttpResponseMessage JsonResp<T>(HttpStatusCode status, T body) =>
        new(status)
        {
            Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json"),
        };

    private static HttpResponseMessage SseResp(params string[] frames) =>
        new(HttpStatusCode.OK)
        {
            Content = new StringContent(string.Concat(frames), Encoding.UTF8, "text/event-stream"),
        };

    private static ServerInfo DefaultServerInfo() =>
        new("Mumbo Test", "0.1.0", "1", LiveKitUrl, "root", 2);

    private static IReadOnlyList<Channel> DefaultChannels() =>
    [
        new("root", null, "Root", "Main", 0, 0, "mumbo-root", "2026-12-25T00:00:00Z"),
        new("lounge", "root", "Lounge", "Chat", 1, 0, "mumbo-lounge", "2026-12-25T00:00:00Z"),
    ];

    private static MessageDto MakeDto(
        string id,
        long seq,
        string clientMsgId,
        string channelId,
        string senderIdentity,
        string senderDisplayName,
        string body,
        string createdAt,
        string scope = "channel",
        string? recipientIdentity = null,
        IReadOnlyList<string>? attachmentIds = null) =>
        new(
            Id: id,
            Seq: seq,
            ClientMsgId: clientMsgId,
            Scope: scope,
            SenderIdentity: senderIdentity,
            Body: body,
            Format: "plain",
            CreatedAt: createdAt,
            ChannelId: channelId,
            SenderDisplayName: senderDisplayName,
            RecipientIdentity: recipientIdentity,
            AttachmentIds: attachmentIds);

    private static async Task WaitUntilAsync(Func<bool> predicate, int timeoutMs = 3000)
    {
        var deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (DateTime.UtcNow < deadline)
        {
            if (predicate())
            {
                return;
            }

            await Task.Delay(15);
        }

        Assert.True(predicate(), "Timed out waiting for expected asynchronous condition.");
    }

    [Fact]
    public void TryBuildServerEvent_DeserializesMessageCreatedWithAttachments()
    {
        const string json = """
            {
              "id": 77,
              "timestamp": "2026-12-25T10:00:00Z",
              "type": "message_created",
              "channel_id": "lounge",
              "room_name": "mumbo-lounge",
              "identity": "bob",
              "message": {
                "id": "msg_101",
                "seq": 42,
                "client_msg_id": "11111111-1111-1111-1111-111111111111",
                "scope": "channel",
                "channel_id": "lounge",
                "sender_identity": "bob",
                "sender_display_name": "Bob",
                "body": "",
                "format": "plain",
                "attachment_ids": ["att_0123456789abcdef0123456789abcdef", "att_fedcba9876543210fedcba9876543210"],
                "created_at": "2026-12-25T10:00:00Z"
              }
            }
            """;

        bool ok = MumboApiClient.TryBuildServerEvent("message_created", "77", [json], out ServerEvent? ev);

        Assert.True(ok);
        Assert.NotNull(ev);
        Assert.Equal("message_created", ev.Type);
        Assert.Equal(77UL, ev.Id);
        Assert.NotNull(ev.Message);
        Assert.Equal("msg_101", ev.Message.Id);
        Assert.Equal(42L, ev.Message.Seq);
        Assert.Equal("11111111-1111-1111-1111-111111111111", ev.Message.ClientMsgId);
        Assert.Equal("lounge", ev.Message.ChannelId);
        Assert.Equal("bob", ev.Message.SenderIdentity);
        Assert.Equal("Bob", ev.Message.SenderDisplayName);
        Assert.Equal(string.Empty, ev.Message.Body);
        Assert.Equal("2026-12-25T10:00:00Z", ev.Message.CreatedAt);
        Assert.NotNull(ev.Message.AttachmentIds);
        Assert.Equal([Att1, Att2], ev.Message.AttachmentIds);
    }

    [Fact]
    public async Task LoadChannelHistoryAsync_ReversesPagesPaginatesDeduplicatesAndGuardsInFlight()
    {
        var requestedQueries = new ConcurrentQueue<string>();
        var firstRequestStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseFirstRequest = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        int loungeRequestCount = 0;

        var handler = new StubHandler(async (req, ct) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            string query = req.RequestUri.Query;
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, DefaultServerInfo());
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, new ChannelsResponse(DefaultChannels()));
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.NotFound);
            if (path == "/api/v1/channels/lounge/messages")
            {
                requestedQueries.Enqueue(query);
                int call = Interlocked.Increment(ref loungeRequestCount);
                if (call == 1)
                {
                    firstRequestStarted.TrySetResult(true);
                    await releaseFirstRequest.Task.WaitAsync(ct);
                    // Newest-first page 1 (includes a leaked DM and wrong-channel entry to verify defense-in-depth).
                    return JsonResp(HttpStatusCode.OK, new MessageListResponse(
                        Messages:
                        [
                            MakeDto("msg_4", 4, "c-4", "lounge", "bob", "Bob", "fourth", "2026-12-25T10:04:00Z"),
                            MakeDto("msg_dm", 5, "c-dm", "lounge", "mallory", "Mallory", "secret", "2026-12-25T10:05:00Z", scope: "direct"),
                            MakeDto("msg_wrong", 6, "c-w", "other", "bob", "Bob", "wrong channel", "2026-12-25T10:06:00Z"),
                            MakeDto("msg_3", 3, "c-3", "lounge", "alice", "Alice", "third", "2026-12-25T10:03:00Z"),
                        ],
                        HasMore: true,
                        NextCursor: "cur/older+1"));
                }

                // Older page 2 (overlaps msg_3 to verify dedupe).
                return JsonResp(HttpStatusCode.OK, new MessageListResponse(
                    Messages:
                    [
                        MakeDto("msg_3", 3, "c-3", "lounge", "alice", "Alice", "third", "2026-12-25T10:03:00Z"),
                        MakeDto("msg_2", 2, "c-2", "lounge", "bob", "Bob", "second", "2026-12-25T10:02:00Z"),
                        MakeDto("msg_1", 1, "c-1", "lounge", "alice", "Alice", "first", "2026-12-25T10:01:00Z"),
                    ],
                    HasMore: false,
                    NextCursor: null));
            }

            if (path == "/api/v1/channels/root/messages")
            {
                return JsonResp(HttpStatusCode.OK, new MessageListResponse([], false));
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            new FakeVoiceTransport(),
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10));

        await session.ConnectAsync(new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice"));

        // Fire two concurrent calls for the same channel; in-flight guard must allow only one HTTP request.
        Task<bool> first = session.LoadChannelHistoryAsync("lounge", loadMore: false, limit: 2);
        Assert.True(await firstRequestStarted.Task.WaitAsync(TimeSpan.FromSeconds(2)));
        bool duplicateInFlight = await session.LoadChannelHistoryAsync("lounge", loadMore: false, limit: 2);
        Assert.False(duplicateInFlight);

        releaseFirstRequest.TrySetResult(true);
        Assert.True(await first);
        Assert.Equal(1, loungeRequestCount);
        Assert.Equal(["msg_3", "msg_4"], session.GetChatMessages("lounge").Select(m => m.Id));

        // Load older page using encoded next_cursor.
        Assert.True(await session.LoadChannelHistoryAsync("lounge", loadMore: true, limit: 2));
        Assert.Equal(2, loungeRequestCount);
        Assert.Equal(["msg_1", "msg_2", "msg_3", "msg_4"], session.GetChatMessages("lounge").Select(m => m.Id));

        // Subsequent loadMore stops cleanly once has_more == false.
        Assert.False(await session.LoadChannelHistoryAsync("lounge", loadMore: true, limit: 2));
        Assert.Equal(2, loungeRequestCount);

        string[] queries = requestedQueries.ToArray();
        Assert.Contains("?limit=2", queries[0]);
        Assert.Contains("before=cur%2Folder%2B1&limit=2", queries[1]);
    }

    [Fact]
    public async Task FirstChannelEntry_LoadsHistoryWhenJoinOverlapsSelectionRequest()
    {
        var selectionStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseSelection = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        int anonymousRequests = 0;
        int joinedRequests = 0;

        var handler = new StubHandler(async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, DefaultServerInfo());
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, new ChannelsResponse(DefaultChannels()));
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/channels/lounge/token")
            {
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    LiveKitUrl, TestJwt, "lounge", "mumbo-lounge", "alice", "Alice", "2099-01-01T00:00:00Z"));
            }

            if (path == "/api/v1/channels/lounge/messages")
            {
                // Like the server: no history without a join token.
                if (req.Headers.Authorization is null)
                {
                    Interlocked.Increment(ref anonymousRequests);
                    selectionStarted.TrySetResult(true);
                    await releaseSelection.Task;
                    return new HttpResponseMessage(HttpStatusCode.Unauthorized);
                }

                Interlocked.Increment(ref joinedRequests);
                return JsonResp(HttpStatusCode.OK, new MessageListResponse(
                    [.. Enumerable.Range(1, 50).Reverse().Select(i => MakeDto(
                        $"msg_{i}", i, $"c-{i}", "lounge", "bob", "Bob", $"message {i}",
                        DateTimeOffset.UnixEpoch.AddMinutes(i).ToString("O"),
                        attachmentIds: i % 5 == 0 ? [Att1, Att2] : null))],
                    HasMore: true,
                    NextCursor: "older"));
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            new FakeVoiceTransport(),
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10));

        await session.ConnectAsync(new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice"));
        Task<bool> selection = session.LoadChannelHistoryAsync("lounge");
        await selectionStarted.Task.WaitAsync(TimeSpan.FromSeconds(5));
        await session.JoinChannelAsync("lounge");
        Assert.Equal(0, joinedRequests);

        releaseSelection.TrySetResult(true);
        Assert.False(await selection);
        for (int i = 0; i < 250 && session.GetChatMessages("lounge").Count(m => !m.IsSystem) < 50; i++)
        {
            await Task.Delay(20);
        }

        Assert.Equal(
            Enumerable.Range(1, 50).Select(i => $"msg_{i}"),
            session.GetChatMessages("lounge").Where(m => !m.IsSystem).Select(m => m.Id));
        Assert.Equal(1, anonymousRequests);
        Assert.Equal(1, joinedRequests);
    }

    [Fact]
    public async Task LoadChannelHistoryAsync_DropsStaleResponseAfterDisconnectAndUsesBearerHeaderOnly()
    {
        var historyStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseHistory = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var observedHeaders = new ConcurrentQueue<(string Path, string? AuthHeader, string Query)>();

        var handler = new StubHandler(async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            string? auth = req.Headers.Authorization?.ToString();
            observedHeaders.Enqueue((path, auth, req.RequestUri.Query));

            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, DefaultServerInfo());
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, new ChannelsResponse(DefaultChannels()));
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.NotFound);
            if (path == "/api/v1/channels/lounge/token")
            {
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    LiveKitUrl, TestJwt, "lounge", "mumbo-lounge", "alice", "Alice", "2099-01-01T00:00:00Z"));
            }

            if (path == "/api/v1/channels/root/messages")
            {
                return JsonResp(HttpStatusCode.OK, new MessageListResponse([], false));
            }

            if (path == "/api/v1/channels/lounge/messages")
            {
                if (historyStarted.TrySetResult(true))
                {
                    await releaseHistory.Task;
                }

                return JsonResp(HttpStatusCode.OK, new MessageListResponse(
                    [MakeDto("msg_stale", 1, "c-stale", "lounge", "bob", "Bob", "stale", "2026-12-25T10:00:00Z")],
                    false));
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            new FakeVoiceTransport(),
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10));

        await session.ConnectAsync(new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice"));
        await session.JoinChannelAsync("lounge");
        Assert.True(await historyStarted.Task.WaitAsync(TimeSpan.FromSeconds(2)));

        // Disconnect before the in-flight response returns.
        await session.DisconnectAsync();
        releaseHistory.TrySetResult(true);
        await Task.Delay(50);

        Assert.Empty(session.GetChatMessages("lounge"));
        Assert.False(session.HasLoadedChatHistory("lounge"));

        var loungeHist = observedHeaders.First(h => h.Path == "/api/v1/channels/lounge/messages");
        Assert.Equal($"Bearer {TestJwt}", loungeHist.AuthHeader);
        Assert.DoesNotContain(TestJwt, loungeHist.Query, StringComparison.Ordinal);

        var rootHist = observedHeaders.FirstOrDefault(h => h.Path == "/api/v1/channels/root/messages");
        if (rootHist.Path is not null)
        {
            Assert.Null(rootHist.AuthHeader);
        }
    }

    [Fact]
    public async Task HandleServerEventAsync_MessageCreatedIngestsPublicDropsDirectAndDispatchesOnSyncContext()
    {
        using var session = new MumboSessionStore(new FakeVoiceTransport());
        var syncContext = new RecordingSyncContext();
        int propertyChanges = 0;
        session.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == "ChatMessages")
            {
                propertyChanges++;
            }
        };

        // Direct message (scope == "direct") must be dropped.
        await session.HandleServerEventAsync(
            new ServerEvent(
                Id: 1,
                Type: "message_created",
                ChannelId: "lounge",
                Message: MakeDto("msg_dm1", 10, "c-dm1", "lounge", "bob", "Bob", "private1", "2026-12-25T10:00:00Z", scope: "direct")),
            syncContext,
            CancellationToken.None);

        // Message with non-empty recipient_identity must be dropped even if scope says "channel".
        await session.HandleServerEventAsync(
            new ServerEvent(
                Id: 2,
                Type: "message_created",
                ChannelId: "lounge",
                Message: MakeDto("msg_dm2", 11, "c-dm2", "lounge", "bob", "Bob", "private2", "2026-12-25T10:00:01Z", scope: "channel", recipientIdentity: "alice")),
            syncContext,
            CancellationToken.None);

        // Null message payload must be ignored safely.
        await session.HandleServerEventAsync(
            new ServerEvent(Id: 3, Type: "message_created", ChannelId: "lounge", Message: null),
            syncContext,
            CancellationToken.None);

        // Valid remote image-only message (empty body, valid attachment_ids, no local upload metadata).
        await session.HandleServerEventAsync(
            new ServerEvent(
                Id: 4,
                Type: "message_created",
                ChannelId: "lounge",
                Message: MakeDto("msg_img", 12, "c-img", "lounge", "macuser", "Mac User", "", "2026-12-25T10:00:02Z", attachmentIds: [Att1])),
            syncContext,
            CancellationToken.None);

        // Before draining syncContext, mutation has NOT occurred off the UI context.
        Assert.Empty(session.GetChatMessages("lounge"));
        Assert.Equal(0, propertyChanges);

        syncContext.Drain();

        IReadOnlyList<ChatMessage> messages = session.GetChatMessages("lounge");
        Assert.Single(messages);
        Assert.Equal("msg_img", messages[0].Id);
        Assert.Equal(12L, messages[0].Seq);
        Assert.Equal(string.Empty, messages[0].Body);
        Assert.Equal([Att1], messages[0].AttachmentIds);
        Assert.Null(session.GetAttachmentMetadata(Att1));
        Assert.Equal(1, propertyChanges);

        // Duplicate delivery of the same message must be a no-op.
        await session.HandleServerEventAsync(
            new ServerEvent(
                Id: 5,
                Type: "message_created",
                ChannelId: "lounge",
                Message: MakeDto("msg_img", 12, "c-img", "lounge", "macuser", "Mac User", "", "2026-12-25T10:00:02Z", attachmentIds: [Att1])),
            syncContext,
            CancellationToken.None);
        syncContext.Drain();

        Assert.Single(session.GetChatMessages("lounge"));
        Assert.Equal(1, propertyChanges);
    }

    [Fact]
    public async Task SendChatMessageAsync_DeduplicatesWhenSseArrivesBeforeOrAfterHttpResponse()
    {
        var postStarted = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var releasePost = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        int postCount = 0;

        var handler = new StubHandler(async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, DefaultServerInfo());
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, new ChannelsResponse(DefaultChannels()));
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.NotFound);
            if (path == "/api/v1/channels/lounge/token")
            {
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    LiveKitUrl, TestJwt, "lounge", "mumbo-lounge", "alice", "Alice", "2099-01-01T00:00:00Z"));
            }

            if (path.EndsWith("/messages", StringComparison.Ordinal) && req.Method == HttpMethod.Get)
            {
                return JsonResp(HttpStatusCode.OK, new MessageListResponse([], false));
            }

            if (path == "/api/v1/channels/lounge/messages" && req.Method == HttpMethod.Post)
            {
                string body = await req.Content!.ReadAsStringAsync();
                CreateMessageRequest? parsed = JsonSerializer.Deserialize<CreateMessageRequest>(body);
                Assert.NotNull(parsed);
                int n = Interlocked.Increment(ref postCount);
                if (n == 1)
                {
                    postStarted.TrySetResult(parsed.ClientMsgId);
                    await releasePost.Task;
                    return JsonResp(HttpStatusCode.OK, new MessageMutationResponse(
                        Message: MakeDto("msg_race1", 10, parsed.ClientMsgId, "lounge", "alice", "Alice", parsed.Body, "2026-12-25T10:01:00Z"),
                        Deduplicated: true));
                }

                if (n == 2)
                {
                    return JsonResp(HttpStatusCode.Created, new MessageMutationResponse(
                        Message: MakeDto("msg_race2", 11, parsed.ClientMsgId, "lounge", "alice", "Alice", parsed.Body, "2026-12-25T10:02:00Z"),
                        Deduplicated: false));
                }

                return new HttpResponseMessage(HttpStatusCode.InternalServerError)
                {
                    Content = new StringContent("""{"error":{"code":"internal_error","message":"boom"}}""", Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            new FakeVoiceTransport(),
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10));

        await session.ConnectAsync(new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice"));
        await session.JoinChannelAsync("lounge");

        // Race 1: SSE arrives BEFORE HTTP 200 (deduplicated: true) response.
        Task<bool> send1 = session.SendChatMessageAsync("lounge", "sse-first");
        string clientMsgId1 = await postStarted.Task.WaitAsync(TimeSpan.FromSeconds(2));

        await session.HandleServerEventAsync(
            new ServerEvent(
                Id: 10,
                Type: "message_created",
                ChannelId: "lounge",
                Message: MakeDto("msg_race1", 10, clientMsgId1, "lounge", "alice", "Alice", "sse-first", "2026-12-25T10:01:00Z")),
            uiContext: null,
            CancellationToken.None);

        releasePost.TrySetResult(true);
        Assert.True(await send1);

        // Race 2: HTTP 201 returns BEFORE SSE arrives.
        Assert.True(await session.SendChatMessageAsync("lounge", "http-first"));
        ChatMessage httpMsg = session.GetChatMessages("lounge").Single(m => m.Body == "http-first");
        await session.HandleServerEventAsync(
            new ServerEvent(
                Id: 11,
                Type: "message_created",
                ChannelId: "lounge",
                Message: MakeDto("msg_race2", 11, httpMsg.ClientMsgId!, "lounge", "alice", "Alice", "http-first", "2026-12-25T10:02:00Z")),
            uiContext: null,
            CancellationToken.None);

        // Failed HTTP POST removes unconfirmed optimistic entry and returns false.
        Assert.False(await session.SendChatMessageAsync("lounge", "will-fail"));

        ChatMessage[] userMessages = session.GetChatMessages("lounge").Where(m => !m.IsSystem).ToArray();
        Assert.Equal(2, userMessages.Length);
        Assert.Equal("msg_race1", userMessages[0].Id);
        Assert.Equal(10L, userMessages[0].Seq);
        Assert.Equal("msg_race2", userMessages[1].Id);
        Assert.Equal(11L, userMessages[1].Seq);
    }

    [Fact]
    public async Task RefreshOnSseLag_FetchesChannelHistoryAndBackfillsMissedMessages()
    {
        int sseCalls = 0;
        int loungeHistoryCalls = 0;

        var handler = new StubHandler((req, ct) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, DefaultServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse(DefaultChannels())));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/channels/lounge/token")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    LiveKitUrl, TestJwt, "lounge", "mumbo-lounge", "alice", "Alice", "2099-01-01T00:00:00Z")));
            }

            if (path == "/api/v1/channels/root/messages")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse([], false)));
            }

            if (path == "/api/v1/channels/lounge/messages")
            {
                int n = Interlocked.Increment(ref loungeHistoryCalls);
                if (n == 1)
                {
                    return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse(
                        [MakeDto("msg_1", 1, "c-1", "lounge", "bob", "Bob", "initial", "2026-12-25T10:00:00Z")],
                        false)));
                }

                return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse(
                    [
                        MakeDto("msg_2", 2, "c-2", "lounge", "bob", "Bob", "missed-during-lag", "2026-12-25T10:01:00Z", attachmentIds: [Att2]),
                        MakeDto("msg_1", 1, "c-1", "lounge", "bob", "Bob", "initial", "2026-12-25T10:00:00Z"),
                    ],
                    false)));
            }

            if (path == "/api/v1/events")
            {
                int n = Interlocked.Increment(ref sseCalls);
                if (n == 1)
                {
                    return Task.FromResult(SseResp("event: lag\ndata: {\"type\":\"lag\",\"reason\":\"replay_gap\"}\n\n"));
                }

                // Wait until cancelled on disconnect.
                var tcs = new TaskCompletionSource<HttpResponseMessage>();
                ct.Register(() => tcs.TrySetCanceled(ct));
                return tcs.Task;
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            new FakeVoiceTransport(),
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10));

        await session.ConnectAsync(new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice"));
        await session.JoinChannelAsync("lounge");

        await WaitUntilAsync(() =>
            session.GetChatMessages("lounge").Any(m => m.Id == "msg_2" && m.Body == "missed-during-lag"));

        ChatMessage[] msgs = session.GetChatMessages("lounge").Where(m => !m.IsSystem).ToArray();
        Assert.Equal(["msg_1", "msg_2"], msgs.Select(m => m.Id));
        Assert.Equal([Att2], msgs[1].AttachmentIds);
        Assert.Null(session.GetAttachmentMetadata(Att2));
        Assert.True(loungeHistoryCalls >= 2);
    }

    [Fact]
    public async Task Sorting_PreservesServerSeqUnderClockSkewAndInterleavesSystemMessages()
    {
        using var session = new MumboSessionStore(new FakeVoiceTransport());

        // Inject skewed timestamps where seq 11 has an earlier timestamp than seq 10.
        await session.HandleServerEventAsync(
            new ServerEvent(
                Id: 2,
                Type: "message_created",
                ChannelId: "lounge",
                Message: MakeDto("msg_11", 11, "c-11", "lounge", "bob", "Bob", "eleven", "2026-12-25T10:00:00.400Z")),
            null,
            CancellationToken.None);

        await session.HandleServerEventAsync(
            new ServerEvent(
                Id: 1,
                Type: "message_created",
                ChannelId: "lounge",
                Message: MakeDto("msg_10", 10, "c-10", "lounge", "alice", "Alice", "ten", "2026-12-25T10:00:00.500Z")),
            null,
            CancellationToken.None);

        session.AppendSystemChatMessage("lounge", "Joined #Lounge.");

        IReadOnlyList<ChatMessage> ordered = session.GetChatMessages("lounge");
        Assert.Equal(3, ordered.Count);
        Assert.Equal("msg_10", ordered[0].Id);
        Assert.Equal("msg_11", ordered[1].Id);
        Assert.True(ordered[2].IsSystem);
    }

    [Fact]
    public async Task RemoveChannel_ClearsHistoryAndDropsInFlightStaleHistory()
    {
        var historyStarted = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseHistory = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);

        var handler = new StubHandler(async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, DefaultServerInfo());
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, new ChannelsResponse(DefaultChannels()));
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.NotFound);
            if (path == "/api/v1/channels/root/messages") return JsonResp(HttpStatusCode.OK, new MessageListResponse([], false));
            if (path == "/api/v1/channels/lounge/messages")
            {
                historyStarted.TrySetResult(true);
                await releaseHistory.Task;
                return JsonResp(HttpStatusCode.OK, new MessageListResponse(
                    [MakeDto("msg_ghost", 1, "c-g", "lounge", "bob", "Bob", "ghost", "2026-12-25T10:00:00Z")],
                    false));
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            new FakeVoiceTransport(),
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10));

        await session.ConnectAsync(new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice"));
        Task<bool> loadTask = session.LoadChannelHistoryAsync("lounge");
        Assert.True(await historyStarted.Task.WaitAsync(TimeSpan.FromSeconds(2)));

        await session.HandleServerEventAsync(
            new ServerEvent(Id: 9, Type: "channel_deleted", ChannelId: "lounge"),
            null,
            CancellationToken.None);

        releaseHistory.TrySetResult(true);
        Assert.False(await loadTask);
        Assert.Empty(session.GetChatMessages("lounge"));
        Assert.False(session.HasLoadedChatHistory("lounge"));
    }

    [Fact]
    public async Task SendChatMessageAsync_DropsStalePostResponseAndFailureAfterServerSwitch()
    {
        var serverAPostStarted = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseServerAPost = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        var serverAFailPostStarted = new TaskCompletionSource<string>(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseServerAFailPost = new TaskCompletionSource<bool>(TaskCreationOptions.RunContinuationsAsynchronously);
        int serverAPostCount = 0;

        var handlerA = new StubHandler(async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, new ServerInfo("ServerA", "0.1.0", "1", LiveKitUrl, "root", 1));
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, new ChannelsResponse([new("root", null, "Root", "", 0, 0, "mumbo-a-root", "2026-12-25T00:00:00Z")]));
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.NotFound);
            if (path == "/api/v1/channels/root/token")
            {
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    LiveKitUrl, "jwt-server-a", "root", "mumbo-a-root", "alice", "Alice", "2099-01-01T00:00:00Z"));
            }

            if (path == "/api/v1/channels/root/messages" && req.Method == HttpMethod.Get)
            {
                return JsonResp(HttpStatusCode.OK, new MessageListResponse([], false));
            }

            if (path == "/api/v1/channels/root/messages" && req.Method == HttpMethod.Post)
            {
                string body = await req.Content!.ReadAsStringAsync();
                CreateMessageRequest parsed = JsonSerializer.Deserialize<CreateMessageRequest>(body)!;
                int call = Interlocked.Increment(ref serverAPostCount);
                if (call == 1)
                {
                    serverAPostStarted.TrySetResult(parsed.ClientMsgId);
                    await releaseServerAPost.Task;
                    return JsonResp(HttpStatusCode.Created, new MessageMutationResponse(
                        Message: MakeDto("msg_from_a", 1, parsed.ClientMsgId, "root", "alice", "Alice", "from-server-a", "2026-12-25T10:00:00Z"),
                        Deduplicated: false));
                }

                serverAFailPostStarted.TrySetResult(parsed.ClientMsgId);
                await releaseServerAFailPost.Task;
                return new HttpResponseMessage(HttpStatusCode.InternalServerError)
                {
                    Content = new StringContent("""{"error":{"code":"internal_error","message":"server-a-failed"}}""", Encoding.UTF8, "application/json"),
                };
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        var handlerB = new StubHandler((req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ServerInfo("ServerB", "0.1.0", "1", LiveKitUrl, "root", 1)));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse([new("root", null, "Root", "", 0, 0, "mumbo-b-root", "2026-12-25T00:00:00Z")])));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
            if (path == "/api/v1/channels/root/token")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    LiveKitUrl, "jwt-server-b", "root", "mumbo-b-root", "alice", "Alice", "2099-01-01T00:00:00Z")));
            }

            if (path == "/api/v1/channels/root/messages" && req.Method == HttpMethod.Get)
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse(
                    [MakeDto("msg_from_b", 1, "c-b", "root", "bob", "Bob", "from-server-b", "2026-12-25T10:05:00Z")],
                    false)));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        using var httpA = new HttpClient(handlerA);
        using var httpB = new HttpClient(handlerB);
        using var session = new MumboSessionStore(
            new FakeVoiceTransport(),
            clientFactory: url => new MumboApiClient(url, url.Contains("server-a", StringComparison.Ordinal) ? httpA : httpB),
            presencePollInterval: TimeSpan.FromMinutes(10));

        await session.ConnectAsync(new ServerBookmark("a", "A", "http://server-a:8080", "alice", "Alice"));
        await session.JoinChannelAsync("root");

        // Start two slow POSTs against Server A (one will succeed, one will fail).
        Task<bool> staleSuccessSend = session.SendChatMessageAsync("root", "from-server-a");
        await serverAPostStarted.Task.WaitAsync(TimeSpan.FromSeconds(2));
        Task<bool> staleFailSend = session.SendChatMessageAsync("root", "fail-from-server-a");
        await serverAFailPostStarted.Task.WaitAsync(TimeSpan.FromSeconds(2));

        // Switch to Server B (which also has channel "root").
        await session.DisconnectAsync();
        await session.ConnectAsync(new ServerBookmark("b", "B", "http://server-b:8080", "alice", "Alice"));
        await session.JoinChannelAsync("root");
        await WaitUntilAsync(() => session.GetChatMessages("root").Any(m => m.Id == "msg_from_b"));
        string? toastBeforeStale = session.LatestToast?.Message;

        // Release both stale Server A POSTs after switching to Server B.
        releaseServerAPost.TrySetResult(true);
        releaseServerAFailPost.TrySetResult(true);
        Assert.False(await staleSuccessSend);
        Assert.False(await staleFailSend);

        ChatMessage[] serverBMessages = session.GetChatMessages("root").Where(m => !m.IsSystem).ToArray();
        Assert.Single(serverBMessages);
        Assert.Equal("msg_from_b", serverBMessages[0].Id);
        Assert.Equal(toastBeforeStale, session.LatestToast?.Message);
    }

    [Fact]
    public async Task SendChatMessageAsync_RefusesMismatchedChannelJoinToken()
    {
        int postCount = 0;
        var transport = new FakeVoiceTransport();
        var handler = new StubHandler((req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, DefaultServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse(DefaultChannels())));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
            if (path == "/api/v1/channels/lounge/token")
            {
                // Return a token whose channel_id is "root" so transport ActiveChannelId becomes "root"
                // while MumboSessionStore records _activeJoinTokenChannelId = "lounge".
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    LiveKitUrl, "jwt-for-lounge", "root", "mumbo-root", "alice", "Alice", "2099-01-01T00:00:00Z")));
            }

            if (path.EndsWith("/messages", StringComparison.Ordinal) && req.Method == HttpMethod.Get)
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse([], false)));
            }

            if (req.Method == HttpMethod.Post && path.EndsWith("/messages", StringComparison.Ordinal))
            {
                Interlocked.Increment(ref postCount);
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.InternalServerError));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        using var http = new HttpClient(handler);
        using var session = new MumboSessionStore(
            transport,
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromMinutes(10));

        await session.ConnectAsync(new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice"));
        await session.JoinChannelAsync("lounge");

        // Precondition: transport says we are in "root", but join JWT is bound to "lounge".
        Assert.Equal("root", session.ActiveChannelId);

        bool sent = await session.SendChatMessageAsync("root", "should-not-use-lounge-jwt");
        Assert.False(sent);
        Assert.Equal(0, postCount);
        Assert.DoesNotContain(session.GetChatMessages("root"), m => !m.IsSystem);
    }
}
