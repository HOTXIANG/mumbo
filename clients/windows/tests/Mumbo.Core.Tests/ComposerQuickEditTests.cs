using System.Net;
using System.Net.Http;
using System.Reflection;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class ComposerQuickEditTests
{
    private sealed class StubHttpHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        : HttpMessageHandler
    {
        public int CallCount { get; private set; }
        public HttpRequestMessage? LastRequest { get; private set; }
        public string? LastBody { get; private set; }

        protected override async Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken)
        {
            CallCount++;
            LastRequest = request;
            if (request.Content is not null)
            {
                LastBody = await request.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false);
            }

            return await handler(request, cancellationToken).ConfigureAwait(false);
        }
    }

    private sealed class FakeVoiceTransport : IVoiceTransport
    {
        public VoiceConnectionState ConnectionState { get; set; } = VoiceConnectionState.Disconnected;
        public string? ActiveChannelId { get; set; }
        public string? ActiveRoomName { get; set; }
        public bool IsMuted { get; set; }
        public bool IsDeafened { get; set; }
        public bool IsTransmitting { get; set; }
        public IReadOnlyList<ParticipantState> Participants { get; set; } = [];

        public event EventHandler? StateChanged;

        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
        {
            ConnectionState = VoiceConnectionState.Connected;
            ActiveChannelId = token.ChannelId;
            ActiveRoomName = token.RoomName;
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task DisconnectAsync(CancellationToken cancellationToken = default)
        {
            ConnectionState = VoiceConnectionState.Disconnected;
            ActiveChannelId = null;
            ActiveRoomName = null;
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default)
        {
            IsMuted = muted;
            return Task.CompletedTask;
        }

        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default)
        {
            IsDeafened = deafened;
            return Task.CompletedTask;
        }

        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default)
        {
            IsTransmitting = transmitting;
            return Task.CompletedTask;
        }
    }

    private static void SetPrivateField(object target, string fieldName, object? value)
    {
        FieldInfo field = target.GetType().GetField(fieldName, BindingFlags.Instance | BindingFlags.NonPublic)
            ?? throw new MissingFieldException(target.GetType().Name, fieldName);
        field.SetValue(target, value);
    }

    private static MumboSessionStore CreateConfiguredStore(
        FakeVoiceTransport transport,
        MumboApiClient apiClient,
        string localIdentity = "you",
        string? joinToken = "join-jwt-secret-123")
    {
        var store = new MumboSessionStore(transport);
        SetPrivateField(store, "_apiClient", apiClient);
        SetPrivateField(store, "_activeJoinToken", joinToken);
        SetPrivateField(store, "_activeJoinTokenChannelId", joinToken is null ? null : "ch1");
        SetPrivateField(store, "_activeBookmark", new ServerBookmark("srv1", "Test", "http://127.0.0.1:8080", localIdentity, "Jordan"));
        return store;
    }

    private static HttpResponseMessage JsonResponse(object payload, HttpStatusCode status = HttpStatusCode.OK) =>
        new(status)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json"),
        };

    private static HttpResponseMessage ErrorResponse(HttpStatusCode status, string code, string message) =>
        JsonResponse(new { error = new { code, message } }, status);

    private static MessageDto MakeMessageDto(
        string id = "msg-1",
        long seq = 10,
        string scope = "channel",
        string? channelId = "ch1",
        string sender = "you",
        string? recipient = null,
        string body = "hello",
        string createdAt = "2026-12-27T01:00:00Z",
        string? editedAt = null,
        string? deletedAt = null,
        IReadOnlyList<string>? mentionIdentities = null,
        bool mentionAll = false,
        string clientMsgId = "client-1") =>
        new(
            Id: id,
            Seq: seq,
            ClientMsgId: clientMsgId,
            Scope: scope,
            SenderIdentity: sender,
            Body: body,
            Format: "plain",
            CreatedAt: createdAt,
            ChannelId: channelId,
            SenderDisplayName: sender,
            RecipientIdentity: recipient,
            MentionIdentities: mentionIdentities,
            MentionAll: mentionAll,
            EditedAt: editedAt,
            DeletedAt: deletedAt);

    // -------------------------------------------------------------------------
    // UpdateMessageRequest & MessageDto Serialization / Redaction
    // -------------------------------------------------------------------------

    [Fact]
    public void UpdateMessageRequest_OmitsNullOptionalFields_AndSerializesEmptyMentionsArray()
    {
        var preserve = new UpdateMessageRequest(Body: "updated");
        string preserveJson = JsonSerializer.Serialize(preserve);
        Assert.Equal("{\"body\":\"updated\"}", preserveJson);

        var clear = new UpdateMessageRequest(
            Body: "updated",
            Format: "plain",
            MentionIdentities: Array.Empty<string>(),
            MentionAll: false);
        using var doc = JsonDocument.Parse(JsonSerializer.Serialize(clear));
        Assert.Equal("updated", doc.RootElement.GetProperty("body").GetString());
        Assert.Equal("plain", doc.RootElement.GetProperty("format").GetString());
        Assert.True(doc.RootElement.TryGetProperty("mention_identities", out JsonElement mentionsEl));
        Assert.Equal(JsonValueKind.Array, mentionsEl.ValueKind);
        Assert.Equal(0, mentionsEl.GetArrayLength());
        Assert.False(doc.RootElement.GetProperty("mention_all").GetBoolean());
        Assert.False(doc.RootElement.TryGetProperty("mentions", out _));
    }

    [Fact]
    public void MessageDto_DeserializesEditedAndDeletedTimestamps_AndRedactsDirectToString()
    {
        const string json = """
            {
              "id": "dm-secret-id",
              "seq": 42,
              "client_msg_id": "c-42",
              "scope": "direct",
              "sender_identity": "alice-secret",
              "recipient_identity": "bob-secret",
              "body": "top secret body",
              "format": "plain",
              "created_at": "2026-12-27T01:00:00Z",
              "edited_at": "2026-12-27T01:05:00Z",
              "deleted_at": "2026-12-27T01:10:00Z"
            }
            """;

        MessageDto? dto = JsonSerializer.Deserialize<MessageDto>(json);
        Assert.NotNull(dto);
        Assert.Equal("2026-12-27T01:05:00Z", dto!.EditedAt);
        Assert.Equal("2026-12-27T01:10:00Z", dto.DeletedAt);

        string summary = dto.ToString();
        Assert.DoesNotContain("dm-secret-id", summary, StringComparison.Ordinal);
        Assert.DoesNotContain("alice-secret", summary, StringComparison.Ordinal);
        Assert.DoesNotContain("bob-secret", summary, StringComparison.Ordinal);
        Assert.DoesNotContain("top secret body", summary, StringComparison.Ordinal);
        Assert.Contains("Edited = True", summary, StringComparison.Ordinal);
        Assert.Contains("Deleted = True", summary, StringComparison.Ordinal);
    }

    // -------------------------------------------------------------------------
    // MumboApiClient PATCH Contract Tests
    // -------------------------------------------------------------------------

    [Fact]
    public async Task UpdateChannelMessageAsync_SendsPatchWithBearerAndReturnsMessage()
    {
        var handler = new StubHttpHandler((_, _) => Task.FromResult(JsonResponse(new
        {
            message = MakeMessageDto(body: "edited text", editedAt: "2026-12-27T02:00:00Z"),
            deduplicated = false,
        })));
        var client = new MumboApiClient("http://127.0.0.1:8080", new HttpClient(handler));

        MessageMutationResponse response = await client.UpdateChannelMessageAsync(
            "ch/1",
            "msg 1",
            new UpdateMessageRequest(Body: "edited text", MentionIdentities: Array.Empty<string>()),
            "tok-abc");

        Assert.Equal("edited text", response.Message.Body);
        Assert.Equal("2026-12-27T02:00:00Z", response.Message.EditedAt);
        Assert.Equal(HttpMethod.Patch, handler.LastRequest!.Method);
        Assert.Equal("/api/v1/channels/ch%2F1/messages/msg%201", handler.LastRequest.RequestUri!.AbsolutePath);
        Assert.Equal("Bearer", handler.LastRequest.Headers.Authorization!.Scheme);
        Assert.Equal("tok-abc", handler.LastRequest.Headers.Authorization.Parameter);
        Assert.Contains("\"mention_identities\":[]", handler.LastBody, StringComparison.Ordinal);
    }

    [Fact]
    public async Task UpdateDirectMessageAsync_SetsNoStore_AndRejectsMentionAll()
    {
        var handler = new StubHttpHandler((_, _) => Task.FromResult(JsonResponse(new
        {
            message = MakeMessageDto(
                id: "dm-1",
                scope: "direct",
                channelId: null,
                recipient: "alice",
                body: "edited dm",
                editedAt: "2026-12-27T02:00:00Z"),
            deduplicated = false,
        })));
        var client = new MumboApiClient("http://127.0.0.1:8080", new HttpClient(handler));

        await Assert.ThrowsAsync<ArgumentException>(() =>
            client.UpdateDirectMessageAsync(
                "alice",
                "dm-1",
                new UpdateMessageRequest(Body: "@all hi", MentionAll: true),
                "tok-dm"));
        Assert.Equal(0, handler.CallCount);

        MessageMutationResponse response = await client.UpdateDirectMessageAsync(
            "alice",
            "dm-1",
            new UpdateMessageRequest(Body: "edited dm"),
            "tok-dm");

        Assert.Equal("edited dm", response.Message.Body);
        Assert.Equal(HttpMethod.Patch, handler.LastRequest!.Method);
        Assert.Equal("/api/v1/direct-messages/alice/messages/dm-1", handler.LastRequest.RequestUri!.AbsolutePath);
        Assert.True(handler.LastRequest.Headers.CacheControl?.NoStore);
        Assert.Equal("tok-dm", handler.LastRequest.Headers.Authorization!.Parameter);
    }

    [Theory]
    [InlineData(HttpStatusCode.Forbidden, "forbidden")]
    [InlineData(HttpStatusCode.NotFound, "not_found")]
    [InlineData(HttpStatusCode.Conflict, "message_deleted")]
    [InlineData(HttpStatusCode.RequestEntityTooLarge, "message_too_large")]
    [InlineData(HttpStatusCode.TooManyRequests, "rate_limited")]
    public async Task UpdateChannelMessageAsync_MapsErrorStatuses_AndRedactsBearerToken(
        HttpStatusCode status,
        string code)
    {
        const string secret = "super-secret-jwt-999";
        var handler = new StubHttpHandler((_, _) => Task.FromResult(
            ErrorResponse(status, code, $"failed for token {secret}")));
        var client = new MumboApiClient("http://127.0.0.1:8080", new HttpClient(handler));

        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.UpdateChannelMessageAsync("ch1", "msg-1", new UpdateMessageRequest("hi"), secret));

        Assert.Equal(status, ex.StatusCode);
        Assert.Equal(code, ex.ErrorCode);
        Assert.DoesNotContain(secret, ex.Message, StringComparison.Ordinal);
    }

    [Fact]
    public async Task UpdateMessageAsync_RejectsOver4096Utf8Bytes()
    {
        var handler = new StubHttpHandler((_, _) => throw new InvalidOperationException("should not send"));
        var client = new MumboApiClient("http://127.0.0.1:8080", new HttpClient(handler));

        string oversized = new('a', AttachmentUploadLimits.MaxMessageBodyBytes + 1);
        await Assert.ThrowsAsync<ArgumentException>(() =>
            client.UpdateChannelMessageAsync("ch1", "msg-1", new UpdateMessageRequest(oversized), "tok"));
        await Assert.ThrowsAsync<ArgumentException>(() =>
            client.UpdateDirectMessageAsync("alice", "dm-1", new UpdateMessageRequest(oversized), "tok"));
        Assert.Equal(0, handler.CallCount);
    }

    // -------------------------------------------------------------------------
    // MumboSessionStore SSE, Merge, No-Op, Optimistic Update & Rollback
    // -------------------------------------------------------------------------

    [Theory]
    [InlineData("message_updated")]
    [InlineData("message_edited")]
    public async Task HandleServerEvent_ChannelEdit_UpdatesInPlace_WithoutUnreadOrMentionBump(string eventType)
    {
        var handler = new StubHttpHandler((_, _) => throw new InvalidOperationException("unexpected http"));
        var client = new MumboApiClient("http://127.0.0.1:8080", new HttpClient(handler));
        using var store = CreateConfiguredStore(new FakeVoiceTransport(), client, localIdentity: "you");

        await store.HandleServerEventAsync(new ServerEvent(
            Type: "message_created",
            Id: 10,
            ChannelId: "ch1",
            Message: MakeMessageDto(id: "m1", seq: 10, sender: "alice", body: "initial"),
            HasWireEventId: true), uiContext: null, CancellationToken.None);

        int unreadBefore = store.GetChannelUnreadCount("ch1");
        int mentionsBefore = store.GetChannelMentionUnreadCount("ch1");
        long revBefore = store.ChatMessagesRevision;

        await store.HandleServerEventAsync(new ServerEvent(
            Type: eventType,
            Id: 11,
            ChannelId: "ch1",
            Message: MakeMessageDto(
                id: "m1",
                seq: 10,
                sender: "alice",
                body: "edited @you",
                editedAt: "2026-12-27T01:05:00Z",
                mentionIdentities: ["you"]),
            HasWireEventId: true), uiContext: null, CancellationToken.None);

        IReadOnlyList<ChatMessage> msgs = store.GetChatMessages("ch1");
        Assert.Single(msgs);
        Assert.Equal("edited @you", msgs[0].Body);
        Assert.NotNull(msgs[0].EditedAt);
        Assert.Equal(unreadBefore, store.GetChannelUnreadCount("ch1"));
        Assert.Equal(mentionsBefore, store.GetChannelMentionUnreadCount("ch1"));
        Assert.True(store.ChatMessagesRevision > revBefore);
    }

    [Theory]
    [InlineData("direct_message_updated")]
    [InlineData("direct_message_edited")]
    public async Task HandleServerEvent_DirectEdit_EnforcesFailClosedAuth_NoCursorAdvance_AndUpdatesPreviewOnly(string eventType)
    {
        var handler = new StubHttpHandler((_, _) => throw new InvalidOperationException("unexpected http"));
        var client = new MumboApiClient("http://127.0.0.1:8080", new HttpClient(handler));
        using var store = CreateConfiguredStore(new FakeVoiceTransport(), client, localIdentity: "you");

        Assert.False(MumboSessionStore.ShouldAdvanceLastEventId(
            new ServerEvent(Type: eventType, Id: 99, HasWireEventId: true)));
        Assert.True(MumboSessionStore.ShouldAdvanceLastEventId(
            new ServerEvent(Type: "message_updated", Id: 99, HasWireEventId: true)));

        await store.HandleServerEventAsync(new ServerEvent(
            Type: "direct_message_created",
            Id: 0,
            Message: MakeMessageDto(id: "dm1", seq: 1, scope: "direct", channelId: null, sender: "alice", recipient: "you", body: "hi")),
            uiContext: null, CancellationToken.None);

        int unreadBefore = store.GetDirectConversationsSnapshot().Single(c => c.PeerIdentity == "alice").UnreadCount;

        // Third-party DM edit must be rejected fail-closed.
        await store.HandleServerEventAsync(new ServerEvent(
            Type: eventType,
            Id: 0,
            Message: MakeMessageDto(
                id: "dm1",
                seq: 1,
                scope: "direct",
                channelId: null,
                sender: "eve",
                recipient: "mallory",
                body: "spoofed",
                editedAt: "2026-12-27T01:02:00Z")),
            uiContext: null, CancellationToken.None);
        Assert.Equal("hi", store.GetDirectMessages("alice").Single().Body);

        // Authorized edit updates in place, coerces mention_all=false, updates preview, does not bump unread.
        await store.HandleServerEventAsync(new ServerEvent(
            Type: eventType,
            Id: 0,
            Message: MakeMessageDto(
                id: "dm1",
                seq: 1,
                scope: "direct",
                channelId: null,
                sender: "alice",
                recipient: "you",
                body: "updated secret",
                editedAt: "2026-12-27T01:03:00Z",
                mentionAll: true)),
            uiContext: null, CancellationToken.None);

        ChatMessage dm = store.GetDirectMessages("alice").Single();
        Assert.Equal("updated secret", dm.Body);
        Assert.NotNull(dm.EditedAt);
        Assert.False(dm.MentionAll);
        Assert.True(dm.IsDirectMessage);

        DirectConversation conv = store.GetDirectConversationsSnapshot().Single(c => c.PeerIdentity == "alice");
        Assert.Equal(unreadBefore, conv.UnreadCount);
        Assert.Equal("updated secret", conv.LastMessagePreview);
    }

    [Fact]
    public async Task HandleServerEvent_UnsequencedIncomingDoesNotDowngradeConfirmedChannelOrDirectMessage()
    {
        var handler = new StubHttpHandler((_, _) => throw new InvalidOperationException("unexpected http"));
        var client = new MumboApiClient("http://127.0.0.1:8080", new HttpClient(handler));
        using var store = CreateConfiguredStore(new FakeVoiceTransport(), client, localIdentity: "you");

        await store.HandleServerEventAsync(new ServerEvent(
            Type: "message_created",
            Id: 5,
            ChannelId: "ch1",
            Message: MakeMessageDto(id: "m1", seq: 5, sender: "you", body: "confirmed", editedAt: "2026-12-27T01:01:00Z"),
            HasWireEventId: true), uiContext: null, CancellationToken.None);
        await store.HandleServerEventAsync(new ServerEvent(
            Type: "message_updated",
            Id: 6,
            ChannelId: "ch1",
            Message: MakeMessageDto(id: "m1", seq: 0, sender: "you", body: "stale-unsequenced"),
            HasWireEventId: true), uiContext: null, CancellationToken.None);

        ChatMessage chMsg = store.GetChatMessages("ch1").Single();
        Assert.Equal("confirmed", chMsg.Body);
        Assert.Equal(5, chMsg.Seq);
        Assert.NotNull(chMsg.EditedAt);

        await store.HandleServerEventAsync(new ServerEvent(
            Type: "direct_message_created",
            Id: 0,
            Message: MakeMessageDto(id: "d1", seq: 7, scope: "direct", channelId: null, sender: "you", recipient: "alice", body: "dm-confirmed", editedAt: "2026-12-27T01:01:00Z")),
            uiContext: null, CancellationToken.None);
        await store.HandleServerEventAsync(new ServerEvent(
            Type: "direct_message_updated",
            Id: 0,
            Message: MakeMessageDto(id: "d1", seq: 0, scope: "direct", channelId: null, sender: "you", recipient: "alice", body: "dm-stale")),
            uiContext: null, CancellationToken.None);

        ChatMessage dmMsg = store.GetDirectMessages("alice").Single();
        Assert.Equal("dm-confirmed", dmMsg.Body);
        Assert.Equal(7, dmMsg.Seq);
        Assert.NotNull(dmMsg.EditedAt);
    }

    [Fact]
    public async Task EditChannelMessageAsync_NoOpSkipsPatch_AndFailureRollsBackExactSnapshot()
    {
        bool shouldFail = true;
        var handler = new StubHttpHandler((_, _) =>
        {
            if (shouldFail)
            {
                return Task.FromResult(ErrorResponse(HttpStatusCode.Conflict, "message_deleted", "deleted"));
            }

            return Task.FromResult(JsonResponse(new
            {
                message = MakeMessageDto(id: "m1", seq: 10, sender: "you", body: "final", editedAt: "2026-12-27T03:00:00Z"),
                deduplicated = false,
            }));
        });
        var client = new MumboApiClient("http://127.0.0.1:8080", new HttpClient(handler));
        using var store = CreateConfiguredStore(new FakeVoiceTransport(), client, localIdentity: "you");

        await store.HandleServerEventAsync(new ServerEvent(
            Type: "message_created",
            Id: 10,
            ChannelId: "ch1",
            Message: MakeMessageDto(id: "m1", seq: 10, sender: "you", body: "original"),
            HasWireEventId: true), uiContext: null, CancellationToken.None);

        // No-op edit (whitespace only) sends zero PATCH calls.
        Assert.True(await store.EditChannelMessageAsync("ch1", "m1", "  original  "));
        Assert.Equal(0, handler.CallCount);

        // Failing edit rolls back to exact previous snapshot and increments revision.
        long revBefore = store.ChatMessagesRevision;
        Assert.False(await store.EditChannelMessageAsync("ch1", "m1", "attempted"));
        Assert.Equal(1, handler.CallCount);
        ChatMessage afterFail = store.GetChatMessages("ch1").Single();
        Assert.Equal("original", afterFail.Body);
        Assert.Null(afterFail.EditedAt);
        Assert.True(store.ChatMessagesRevision > revBefore);

        // Successful edit commits edited_at from server.
        shouldFail = false;
        Assert.True(await store.EditChannelMessageAsync("ch1", "m1", "final"));
        ChatMessage afterOk = store.GetChatMessages("ch1").Single();
        Assert.Equal("final", afterOk.Body);
        Assert.NotNull(afterOk.EditedAt);
    }

    [Fact]
    public async Task EditDirectMessageAsync_RedactsFailureToast_AndRejectsOtherUsersMessage()
    {
        var handler = new StubHttpHandler((_, _) => Task.FromResult(
            ErrorResponse(HttpStatusCode.Forbidden, "forbidden", "alice private body leaked")));
        var client = new MumboApiClient("http://127.0.0.1:8080", new HttpClient(handler));
        using var store = CreateConfiguredStore(new FakeVoiceTransport(), client, localIdentity: "you");

        await store.HandleServerEventAsync(new ServerEvent(
            Type: "direct_message_created",
            Id: 0,
            Message: MakeMessageDto(id: "d-other", seq: 1, scope: "direct", channelId: null, sender: "alice", recipient: "you", body: "theirs")),
            uiContext: null, CancellationToken.None);
        await store.HandleServerEventAsync(new ServerEvent(
            Type: "direct_message_created",
            Id: 0,
            Message: MakeMessageDto(id: "d-own", seq: 2, scope: "direct", channelId: null, sender: "you", recipient: "alice", body: "mine")),
            uiContext: null, CancellationToken.None);

        // Author-only guard blocks editing peer's message without issuing HTTP.
        Assert.False(await store.EditDirectMessageAsync("alice", "d-other", "hijack"));
        Assert.Equal(0, handler.CallCount);

        // Own message fails on 403, rolls back, and keeps toast redacted.
        Assert.False(await store.EditDirectMessageAsync("alice", "d-own", "new secret"));
        Assert.Equal(1, handler.CallCount);
        Assert.Equal("mine", store.GetDirectMessages("alice").Single(m => m.Id == "d-own").Body);
        ToastMessage? toast = store.LatestToast;
        Assert.NotNull(toast);
        Assert.DoesNotContain("alice", toast!.Message, StringComparison.OrdinalIgnoreCase);
        Assert.DoesNotContain("new secret", toast.Message, StringComparison.OrdinalIgnoreCase);
    }

    // -------------------------------------------------------------------------
    // TimelineDiffPlanner / BuildContentSignature
    // -------------------------------------------------------------------------

    [Fact]
    public void TimelineDiffPlanner_DetectsEditedAtAndDeletedAtChangesEvenWhenBodyUnchanged()
    {
        var ctx = new TimelineRenderContext("you", IsConnected: true, IsRightToLeft: false, IsDirectConversation: false);
        var baseTime = new DateTimeOffset(2026, 12, 27, 1, 0, 0, TimeSpan.Zero);
        var original = new ChatMessage("m1", "ch1", "you", "Jordan", "same body", baseTime, Seq: 1);
        var edited = original with { EditedAt = baseTime.AddMinutes(2) };
        var deleted = original with { DeletedAt = baseTime.AddMinutes(5) };

        IReadOnlyList<TimelineRowSnapshot> s1 = TimelineDiffPlanner.BuildSnapshots([original], ctx);
        IReadOnlyList<TimelineRowSnapshot> s2 = TimelineDiffPlanner.BuildSnapshots([edited], ctx);
        IReadOnlyList<TimelineRowSnapshot> s3 = TimelineDiffPlanner.BuildSnapshots([deleted], ctx);

        Assert.NotEqual(s1[0].ContentSignature, s2[0].ContentSignature);
        Assert.NotEqual(s1[0].ContentSignature, s3[0].ContentSignature);
        Assert.NotEqual(s2[0].ContentSignature, s3[0].ContentSignature);

        TimelineDiffPlan plan = TimelineDiffPlanner.Plan(s1, ctx, s2, ctx);
        Assert.NotEqual(TimelineDiffKind.NoOp, plan.Kind);
    }

    // -------------------------------------------------------------------------
    // ComposerQuickEditResolver Truth Table
    // -------------------------------------------------------------------------

    [Theory]
    [InlineData(true, false, true, false, false, false, true, ComposerQuickEditKeyAction.PassThrough)]   // IME blocks
    [InlineData(false, true, true, false, false, false, true, ComposerQuickEditKeyAction.PassThrough)]   // @mention blocks
    [InlineData(false, false, false, false, false, false, true, ComposerQuickEditKeyAction.PassThrough)] // non-empty blocks
    [InlineData(false, false, true, true, false, false, true, ComposerQuickEditKeyAction.PassThrough)]   // attachment blocks
    [InlineData(false, false, true, false, true, false, true, ComposerQuickEditKeyAction.PassThrough)]   // replying blocks
    [InlineData(false, false, true, false, false, true, true, ComposerQuickEditKeyAction.PassThrough)]   // already editing blocks
    [InlineData(false, false, true, false, false, false, false, ComposerQuickEditKeyAction.PassThrough)] // no target blocks
    [InlineData(false, false, true, false, false, false, true, ComposerQuickEditKeyAction.EditLastMessage)]
    public void ResolveArrowUpAction_FollowsStrictPrecedence(
        bool ime,
        bool mention,
        bool empty,
        bool attachments,
        bool replying,
        bool alreadyEditing,
        bool hasTarget,
        ComposerQuickEditKeyAction expected)
    {
        Assert.Equal(
            expected,
            ComposerQuickEditResolver.ResolveArrowUpAction(
                ime, mention, empty, attachments, replying, alreadyEditing, hasTarget));
    }

    [Theory]
    [InlineData(true, false, true, ComposerQuickEditKeyAction.PassThrough)]  // IME wins
    [InlineData(false, true, true, ComposerQuickEditKeyAction.PassThrough)]  // @mention wins
    [InlineData(false, false, false, ComposerQuickEditKeyAction.PassThrough)]
    [InlineData(false, false, true, ComposerQuickEditKeyAction.CancelEdit)]
    public void ResolveEscapeAction_FollowsStrictPrecedence(
        bool ime,
        bool mention,
        bool editing,
        ComposerQuickEditKeyAction expected)
    {
        Assert.Equal(expected, ComposerQuickEditResolver.ResolveEscapeAction(ime, mention, editing));
    }

    [Fact]
    public void FindLatestEditableMessage_SkipsIneligibleMessages_InChannelsAndDirectMessages()
    {
        DateTimeOffset t = new(2026, 12, 27, 1, 0, 0, TimeSpan.Zero);
        var messages = new List<ChatMessage>
        {
            new("m-old", "ch1", "you", "You", "oldest own", t, Seq: 1),
            new("m-target", "ch1", "you", "You", "latest valid own", t.AddSeconds(1), Seq: 2),
            new("m-other", "ch1", "alice", "Alice", "other user", t.AddSeconds(2), Seq: 3),
            new("m-system", "ch1", "you", "You", "system notice", t.AddSeconds(3), IsSystem: true, Seq: 4),
            new("m-deleted", "ch1", "you", "You", "deleted body", t.AddSeconds(4), Seq: 5, DeletedAt: t.AddSeconds(10)),
            new("m-ws", "ch1", "you", "You", "   \n  ", t.AddSeconds(5), Seq: 6),
            new("c-opt", "ch1", "you", "You", "optimistic echo", t.AddSeconds(6), ClientMsgId: "c-opt", Seq: null),
        };

        ChatMessage? found = ComposerQuickEditResolver.FindLatestEditableMessage(messages, "you");
        Assert.NotNull(found);
        Assert.Equal("m-target", found!.Id);

        var dmMessages = new List<ChatMessage>
        {
            new("dm-1", "alice", "you", "You", "dm editable", t, Seq: 10, IsDirectMessage: true),
            new("dm-2", "alice", "alice", "Alice", "peer reply", t.AddSeconds(1), Seq: 11, IsDirectMessage: true),
        };
        ChatMessage? dmFound = ComposerQuickEditResolver.FindLatestEditableMessage(dmMessages, " you ");
        Assert.NotNull(dmFound);
        Assert.Equal("dm-1", dmFound!.Id);

        Assert.Null(ComposerQuickEditResolver.FindLatestEditableMessage(messages, null));
        Assert.Null(ComposerQuickEditResolver.FindLatestEditableMessage(messages, "bob"));
    }

    [Fact]
    public void IsNoOpEdit_TrimsWhitespaceOrdinally()
    {
        var target = new ChatMessage("m1", "ch1", "you", "You", "  Hello World  ", DateTimeOffset.UtcNow, Seq: 1);
        Assert.True(ComposerQuickEditResolver.IsNoOpEdit(target, "Hello World"));
        Assert.True(ComposerQuickEditResolver.IsNoOpEdit(target, "\n Hello World \t"));
        Assert.False(ComposerQuickEditResolver.IsNoOpEdit(target, "hello world"));
        Assert.False(ComposerQuickEditResolver.IsNoOpEdit(target, "Hello World!"));
    }
}
