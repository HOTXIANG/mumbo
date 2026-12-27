using System.Net;
using System.Net.Http;
using System.Reflection;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class MentionsAndDirectMessagesTests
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
        public int DisconnectCalls { get; private set; }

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
            DisconnectCalls++;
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
        string? joinToken = "join-jwt-123")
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

    // -------------------------------------------------------------------------
    // DTO Serialization & Redacted ToString()
    // -------------------------------------------------------------------------

    [Fact]
    public void CreateMessageRequest_OmitsEmptyMentionsAndFalseMentionAll()
    {
        var req = new CreateMessageRequest(ClientMsgId: "11111111-1111-1111-1111-111111111111", Body: "hello");
        string json = JsonSerializer.Serialize(req);

        Assert.DoesNotContain("mention_identities", json, StringComparison.Ordinal);
        Assert.DoesNotContain("mention_all", json, StringComparison.Ordinal);
    }

    [Fact]
    public void MessageDto_And_CreateMessageRequest_RoundTripMentions()
    {
        var req = new CreateMessageRequest(
            ClientMsgId: "11111111-1111-1111-1111-111111111111",
            Body: "Hey @maya @all",
            MentionIdentities: ["maya"],
            MentionAll: true);
        string reqJson = JsonSerializer.Serialize(req);
        Assert.Contains("\"mention_identities\":[\"maya\"]", reqJson, StringComparison.Ordinal);
        Assert.Contains("\"mention_all\":true", reqJson, StringComparison.Ordinal);

        string legacyJson = """
            {"id":"m1","seq":1,"client_msg_id":"c1","scope":"channel","sender_identity":"alex","body":"hi","format":"plain","created_at":"2026-12-26T01:00:00Z","channel_id":"ch1"}
            """;
        MessageDto? decoded = JsonSerializer.Deserialize<MessageDto>(legacyJson);
        Assert.NotNull(decoded);
        Assert.Null(decoded!.MentionIdentities);
        Assert.False(decoded.MentionAll);

        string mentionJson = """
            {"id":"m2","seq":2,"client_msg_id":"c2","scope":"channel","sender_identity":"alex","body":"hi @maya","format":"plain","created_at":"2026-12-26T01:01:00Z","channel_id":"ch1","mention_identities":["maya"],"mention_all":true}
            """;
        MessageDto? decodedMentions = JsonSerializer.Deserialize<MessageDto>(mentionJson);
        Assert.NotNull(decodedMentions);
        Assert.Equal(["maya"], decodedMentions!.MentionIdentities);
        Assert.True(decodedMentions.MentionAll);
    }

    [Fact]
    public void DirectConversation_And_DirectMessageDto_RedactSensitiveFieldsInToString()
    {
        var conv = new DirectConversation(
            PeerIdentity: "secret-peer-xyz",
            LastMessageId: "dm-secret-id-999",
            LastMessageSeq: 42,
            LastMessagePreview: "TOP SECRET MESSAGE BODY",
            LastMessageSenderIdentity: "secret-sender-xyz",
            LastMessageAt: "2026-12-26T02:00:00Z",
            UnreadCount: 3,
            PeerDisplayName: "Alice Secret",
            PeerHasAvatar: true,
            PeerAvatarETag: "etag-secret");

        string convText = conv.ToString();
        Assert.DoesNotContain("secret-peer-xyz", convText, StringComparison.Ordinal);
        Assert.DoesNotContain("dm-secret-id-999", convText, StringComparison.Ordinal);
        Assert.DoesNotContain("TOP SECRET MESSAGE BODY", convText, StringComparison.Ordinal);
        Assert.DoesNotContain("secret-sender-xyz", convText, StringComparison.Ordinal);
        Assert.DoesNotContain("Alice Secret", convText, StringComparison.Ordinal);

        var listResp = new DirectConversationListResponse([conv]);
        string listText = listResp.ToString();
        Assert.DoesNotContain("secret-peer-xyz", listText, StringComparison.Ordinal);
        Assert.DoesNotContain("TOP SECRET MESSAGE BODY", listText, StringComparison.Ordinal);

        var dmDto = new MessageDto(
            Id: "dm-id-77",
            Seq: 7,
            ClientMsgId: "client-77",
            Scope: "direct",
            SenderIdentity: "alice-secret",
            Body: "PRIVATE DM CONTENT",
            Format: "plain",
            CreatedAt: "2026-12-26T02:00:00Z",
            RecipientIdentity: "bob-secret");
        string dtoText = dmDto.ToString();
        Assert.DoesNotContain("PRIVATE DM CONTENT", dtoText, StringComparison.Ordinal);
        Assert.DoesNotContain("alice-secret", dtoText, StringComparison.Ordinal);
        Assert.DoesNotContain("bob-secret", dtoText, StringComparison.Ordinal);
        Assert.DoesNotContain("dm-id-77", dtoText, StringComparison.Ordinal);
    }

    // -------------------------------------------------------------------------
    // MumboApiClient DM Endpoints & SSE Ephemeral Frame Handling
    // -------------------------------------------------------------------------

    [Fact]
    public async Task MumboApiClient_ListAndSendDirectMessages_EnforceBearerNoStoreAndRejectMentionAll()
    {
        var handler = new StubHttpHandler((req, _) =>
        {
            if (req.Method == HttpMethod.Get && req.RequestUri!.PathAndQuery == "/api/v1/direct-messages?limit=25")
            {
                return Task.FromResult(JsonResponse(new DirectConversationListResponse(
                [
                    new DirectConversation("maya", "dm1", 1, "hello", "maya", "2026-12-26T02:00:00Z", 1, "Maya"),
                ])));
            }

            if (req.Method == HttpMethod.Post && req.RequestUri!.PathAndQuery == "/api/v1/direct-messages/maya")
            {
                return Task.FromResult(JsonResponse(new MessageMutationResponse(
                    new MessageDto("dm2", 2, "c2", "direct", "you", "hey", "plain", "2026-12-26T02:01:00Z", RecipientIdentity: "maya"),
                    Deduplicated: false), HttpStatusCode.Created));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        DirectConversationListResponse inbox = await client.ListDirectConversationsAsync("jwt-token-123", limit: 25);
        Assert.Single(inbox.Conversations);
        Assert.Equal("Bearer", handler.LastRequest!.Headers.Authorization?.Scheme);
        Assert.Equal("jwt-token-123", handler.LastRequest.Headers.Authorization?.Parameter);
        Assert.True(handler.LastRequest.Headers.CacheControl?.NoStore);

        // Client-side rejection of mention_all: true BEFORE any network request!
        int callsBefore = handler.CallCount;
        await Assert.ThrowsAsync<ArgumentException>(() =>
            client.SendDirectMessageAsync(
                "maya",
                new CreateMessageRequest("22222222-2222-2222-2222-222222222222", Body: "hi @all", MentionAll: true),
                "jwt-token-123"));
        Assert.Equal(callsBefore, handler.CallCount);

        MessageMutationResponse sent = await client.SendDirectMessageAsync(
            "maya",
            new CreateMessageRequest("33333333-3333-3333-3333-333333333333", Body: "hey"),
            "jwt-token-123");
        Assert.Equal("dm2", sent.Message.Id);
        Assert.Equal("Bearer", handler.LastRequest.Headers.Authorization?.Scheme);
        Assert.Equal("jwt-token-123", handler.LastRequest.Headers.Authorization?.Parameter);
        Assert.True(handler.LastRequest.Headers.CacheControl?.NoStore);
        Assert.DoesNotContain("mention_all", handler.LastBody, StringComparison.Ordinal);
    }

    [Fact]
    public void TryBuildServerEvent_DirectMessageCreatedWithIdZero_DoesNotSetWireEventId()
    {
        string json = """
            {"id":0,"timestamp":"2026-12-26T02:00:00Z","type":"direct_message_created","identity":"maya","message":{"id":"dm1","seq":1,"client_msg_id":"c1","scope":"direct","sender_identity":"maya","recipient_identity":"you","body":"secret","format":"plain","created_at":"2026-12-26T02:00:00Z"}}
            """;

        bool ok = MumboApiClient.TryBuildServerEvent("direct_message_created", null, [json], out ServerEvent? ev);
        Assert.True(ok);
        Assert.NotNull(ev);
        Assert.False(ev!.HasWireEventId);
        Assert.Equal("direct_message_created", ev.Type);
        Assert.Equal("direct", ev.Message?.Scope);

        bool okZeroHeader = MumboApiClient.TryBuildServerEvent("direct_message_created", "0", [json], out ServerEvent? evZero);
        Assert.True(okZeroHeader);
        Assert.False(evZero!.HasWireEventId);
    }

    [Fact]
    public void IsAuthorizedDirectMessageEvent_IsFailClosed()
    {
        var validInbound = new MessageDto("dm1", 1, "c1", "direct", "maya", "hi", "plain", "2026-12-26T02:00:00Z", RecipientIdentity: "you");
        var validOutbound = new MessageDto("dm2", 2, "c2", "direct", "you", "yo", "plain", "2026-12-26T02:01:00Z", RecipientIdentity: "maya");
        var thirdParty = new MessageDto("dm3", 3, "c3", "direct", "alice", "hi", "plain", "2026-12-26T02:02:00Z", RecipientIdentity: "bob");
        var channelMsg = new MessageDto("m1", 1, "c4", "channel", "maya", "hi", "plain", "2026-12-26T02:02:00Z", ChannelId: "ch1", RecipientIdentity: "you");
        var selfEcho = new MessageDto("dm4", 4, "c5", "direct", "you", "hi", "plain", "2026-12-26T02:02:00Z", RecipientIdentity: "you");

        Assert.True(ReadReceiptPolicy.IsAuthorizedDirectMessageEvent(validInbound, "you"));
        Assert.True(ReadReceiptPolicy.IsAuthorizedDirectMessageEvent(validOutbound, "you"));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectMessageEvent(thirdParty, "you"));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectMessageEvent(channelMsg, "you"));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectMessageEvent(selfEcho, "you"));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectMessageEvent(validInbound, null));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectMessageEvent(validInbound, " "));
        Assert.False(ReadReceiptPolicy.IsAuthorizedDirectMessageEvent(null, "you"));
    }

    // -------------------------------------------------------------------------
    // Mention Parser, Sorter, Tokenizer, Matcher
    // -------------------------------------------------------------------------

    [Theory]
    [InlineData("@", 1, "")]
    [InlineData("@ma", 3, "ma")]
    [InlineData("Hello @al", 9, "al")]
    [InlineData("你好@小明", 5, "小明")]
    [InlineData("(@bob", 5, "bob")]
    [InlineData("hi 😀 @sam", 10, "sam")]
    public void MentionQueryParser_AcceptsValidBoundaries(string text, int cursor, string expectedQuery)
    {
        MentionActiveQuery? result = MentionQueryParser.ExtractActiveQuery(text, cursor);
        Assert.NotNull(result);
        Assert.Equal(expectedQuery, result!.Value.Query);
    }

    [Theory]
    [InlineData("alice@example.com", 17)]
    [InlineData("foo.bar@baz", 11)]
    [InlineData("user_1@host", 11)]
    [InlineData("a+b@c", 5)]
    [InlineData("hello world", 11)]
    [InlineData("@two words", 10)]
    public void MentionQueryParser_RejectsEmailsAndInvalidTriggers(string text, int cursor)
    {
        Assert.Null(MentionQueryParser.ExtractActiveQuery(text, cursor));
    }

    [Fact]
    public void MentionQueryParser_IsSafeOnSurrogatePairs()
    {
        string emoji = "😀"; // 2 UTF-16 code units
        Assert.Null(MentionQueryParser.ExtractActiveQuery($"@{emoji}", 2));
        MentionActiveQuery? after = MentionQueryParser.ExtractActiveQuery($"@{emoji}", 3);
        Assert.NotNull(after);
        Assert.Equal(emoji, after!.Value.Query);
    }

    [Fact]
    public void MentionCandidateSorter_ExcludesSelf_HidesAllInDm_RanksChannelFirst()
    {
        var users = new[]
        {
            new MentionCandidate("you", "Jordan", IsInActiveChannel: true, IsOnline: true),
            new MentionCandidate("noah", "Noah", IsRecent: true),
            new MentionCandidate("alex", "Alex", IsOnline: true),
            new MentionCandidate("maya", "Maya", IsInActiveChannel: true, IsOnline: true),
        };

        IReadOnlyList<MentionCandidate> channelRanked = MentionCandidateSorter.Filter(
            query: "",
            users: users,
            localIdentity: "you",
            includeAll: true,
            isDirectMessage: false);
        Assert.Equal(["all", "maya", "alex", "noah"], channelRanked.Select(c => c.Identity).ToArray());
        Assert.True(channelRanked[0].IsAll);

        IReadOnlyList<MentionCandidate> dmRanked = MentionCandidateSorter.Filter(
            query: "",
            users: users,
            localIdentity: "you",
            includeAll: true,
            isDirectMessage: true);
        Assert.DoesNotContain(dmRanked, c => c.IsAll);
        Assert.Equal(["maya", "alex", "noah"], dmRanked.Select(c => c.Identity).ToArray());
    }

    [Fact]
    public void MentionTokenizer_PreservesExactText_UsesLongestPrefix_AndPreventsPhantomMentions()
    {
        string body = "你好@alexander 和 @alex 与 @all 以及 alice@example.com 😀";
        IReadOnlyList<MentionSegment> segments = MentionTokenizer.Tokenize(body, ["alex", "alexander"], mentionAll: true);
        Assert.Equal(body, string.Concat(segments.Select(s => s.Text)));
        Assert.Contains(segments, s => s.Kind == MentionSegmentKind.User && s.Identity == "alexander");
        Assert.Contains(segments, s => s.Kind == MentionSegmentKind.User && s.Identity == "alex");
        Assert.Contains(segments, s => s.Kind == MentionSegmentKind.All && s.Text == "@all");

        // @all is plain text when mentionAll == false.
        IReadOnlyList<MentionSegment> noAll = MentionTokenizer.Tokenize("Hey @all!", null, mentionAll: false);
        Assert.Single(noAll);
        Assert.Equal(MentionSegmentKind.Text, noAll[0].Kind);

        // ExtractMentions strips removed phantom identities and forces mentionAll=false in DM.
        var (dmIds, dmAll) = MentionTokenizer.ExtractMentions("hi @maya @all", ["maya", "removed_user"], isDirectMessage: true);
        Assert.Equal(["maya"], dmIds);
        Assert.False(dmAll);
    }

    [Fact]
    public void MentionMatcher_SuppressesSelfAndDirectMentionAll()
    {
        var selfSent = new ChatMessage("1", "ch1", "you", "You", "@you @all", DateTimeOffset.UtcNow, MentionIdentities: ["you"], MentionAll: true);
        var dmWithAllFlag = new ChatMessage("2", "maya", "maya", "Maya", "@all", DateTimeOffset.UtcNow, MentionAll: true, IsDirectMessage: true);
        var channelMention = new ChatMessage("3", "ch1", "maya", "Maya", "@you hi", DateTimeOffset.UtcNow, MentionIdentities: ["you"]);

        Assert.False(MentionMatcher.IsMentioningUser(selfSent, "you"));
        Assert.False(MentionMatcher.IsMentioningUser(dmWithAllFlag, "you"));
        Assert.True(MentionMatcher.IsMentioningUser(channelMention, "you"));
    }

    // -------------------------------------------------------------------------
    // Design Token WCAG AA Contrast Verification & Formatters
    // -------------------------------------------------------------------------

    [Fact]
    public void DesignTokens_MeetWcagAaContrast()
    {
        var white = ((byte)0xFF, (byte)0xFF, (byte)0xFF);
        var dmBadgeRgb = (DirectMessageUiTokens.UnreadBadgeFill.R, DirectMessageUiTokens.UnreadBadgeFill.G, DirectMessageUiTokens.UnreadBadgeFill.B);
        Assert.Equal(((byte)0xFF, (byte)0xD7, (byte)0x00, (byte)0x15), DirectMessageUiTokens.UnreadBadgeFill);
        Assert.Equal(MumboAccentPalette.UnreadBadgeRedLight, dmBadgeRgb);
        Assert.Equal(MumboAccentPalette.UnreadBadgeRedDark, dmBadgeRgb);

        Assert.True(WcagContrastHelper.ComputeContrastRatio(white, (MentionUiTokens.BadgeFill.R, MentionUiTokens.BadgeFill.G, MentionUiTokens.BadgeFill.B)) >= 4.5);
        Assert.True(WcagContrastHelper.ComputeContrastRatio(white, dmBadgeRgb) >= 4.5);
        Assert.Equal((0.0, 18.0), MumboAccentPalette.GetUnreadBadgeMetrics(1));
        Assert.Equal((0.0, 18.0), MumboAccentPalette.GetUnreadBadgeMetrics(9));
        Assert.Equal((5.0, 18.0), MumboAccentPalette.GetUnreadBadgeMetrics(10));
        Assert.Equal((5.0, 18.0), MumboAccentPalette.GetUnreadBadgeMetrics(100));

        Assert.True(WcagContrastHelper.ComputeContrastRatio(
            (DirectMessageUiTokens.BackCapsuleFgLight.R, DirectMessageUiTokens.BackCapsuleFgLight.G, DirectMessageUiTokens.BackCapsuleFgLight.B),
            (DirectMessageUiTokens.BackCapsuleBgLight.R, DirectMessageUiTokens.BackCapsuleBgLight.G, DirectMessageUiTokens.BackCapsuleBgLight.B)) >= 4.5);
        Assert.True(WcagContrastHelper.ComputeContrastRatio(
            (DirectMessageUiTokens.BackCapsuleFgDark.R, DirectMessageUiTokens.BackCapsuleFgDark.G, DirectMessageUiTokens.BackCapsuleFgDark.B),
            (DirectMessageUiTokens.BackCapsuleBgDark.R, DirectMessageUiTokens.BackCapsuleBgDark.G, DirectMessageUiTokens.BackCapsuleBgDark.B)) >= 4.5);

        foreach (var color in AvatarFallbackStyle.Palette)
        {
            Assert.True(WcagContrastHelper.ComputeContrastRatio(white, color) >= 4.5);
        }
    }

    [Fact]
    public void Formatters_FormatRelativeTime_Preview_And_AccessibilityLabels()
    {
        var now = new DateTimeOffset(2026, 12, 26, 12, 0, 0, TimeSpan.Zero);
        Assert.Equal("now", DirectMessageFormatter.FormatRelativeTimestamp(now.AddSeconds(-20).ToString("O"), now));
        Assert.Equal("5m", DirectMessageFormatter.FormatRelativeTimestamp(now.AddMinutes(-5).ToString("O"), now));
        Assert.Equal("2h", DirectMessageFormatter.FormatRelativeTimestamp(now.AddHours(-2).ToString("O"), now));
        Assert.Equal("3d", DirectMessageFormatter.FormatRelativeTimestamp(now.AddDays(-3).ToString("O"), now));

        Assert.Equal("You: hi there", DirectMessageFormatter.FormatPreview("hi   there", "you", "you"));
        Assert.Equal("[Image]", DirectMessageFormatter.FormatPreview("", "maya", "you", hasAttachments: true));
        Assert.Equal("1 unread mention", MentionBadgeFormatter.FormatAccessibilityLabel(1));
        Assert.Equal("4 unread mentions", MentionBadgeFormatter.FormatAccessibilityLabel(4));
        Assert.Equal("1 unread direct message", DirectMessageFormatter.FormatUnreadAccessibilityLabel(1));
        Assert.Equal("3 unread direct messages", DirectMessageFormatter.FormatUnreadAccessibilityLabel(3));
    }

    // -------------------------------------------------------------------------
    // MumboSessionStore Integration: SSE, Separation, Merge Guard, Wipes
    // -------------------------------------------------------------------------

    [Fact]
    public async Task SessionStore_DirectMessageCreatedSse_EnforcesIsolationAndNotifications()
    {
        var transport = new FakeVoiceTransport();
        var handler = new StubHttpHandler((req, _) =>
        {
            if (req.RequestUri!.PathAndQuery == "/api/v1/direct-messages/maya" && req.Method == HttpMethod.Post)
            {
                return Task.FromResult(JsonResponse(new MessageMutationResponse(
                    new MessageDto("dm-sent", 2, "c-sent", "direct", "you", "reply", "plain", "2026-12-26T02:02:00Z",
                        RecipientIdentity: "maya", MentionAll: true),
                    Deduplicated: false), HttpStatusCode.Created));
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        using var http = new HttpClient(handler);
        var apiClient = new MumboApiClient("http://127.0.0.1:8080", http);
        using MumboSessionStore store = CreateConfiguredStore(transport, apiClient);

        var notifications = new List<MentionNotificationEventArgs>();
        store.MentionNotificationRaised += (_, args) => notifications.Add(args);

        // 1. Third-party DM MUST be silently dropped.
        await store.HandleServerEventAsync(new ServerEvent(
            Id: 0,
            Type: "direct_message_created",
            Message: new MessageDto("dm-evil", 9, "c-evil", "direct", "alice", "secret", "plain", "2026-12-26T02:00:00Z", RecipientIdentity: "bob")),
            uiContext: null,
            CancellationToken.None);
        Assert.Empty(store.GetDirectConversationsSnapshot());
        Assert.Empty(store.GetDirectMessages("alice"));
        Assert.Empty(store.GetChatMessages("ch1"));
        Assert.Empty(notifications);

        // 2. Authorized attachment-only DM updates inbox with "[Image]" preview & unread count = 1, NOT channel timeline.
        await store.HandleServerEventAsync(new ServerEvent(
            Id: 0,
            Type: "direct_message_created",
            Message: new MessageDto("dm-1", 1, "c-1", "direct", "maya", "", "plain", "2026-12-26T02:01:00Z",
                SenderDisplayName: "Maya",
                RecipientIdentity: "you",
                AttachmentIds: ["att_0123456789abcdef0123456789abcdef"],
                MentionAll: true)),
            uiContext: null,
            CancellationToken.None);

        Assert.Empty(store.GetChatMessages("ch1"));
        IReadOnlyList<ChatMessage> mayaThread = store.GetDirectMessages("maya");
        Assert.Single(mayaThread);
        Assert.False(mayaThread[0].MentionAll); // coerced false!
        Assert.True(mayaThread[0].IsDirectMessage);

        IReadOnlyList<DirectConversation> inbox = store.GetDirectConversationsSnapshot();
        Assert.Single(inbox);
        Assert.Equal("[Image]", inbox[0].LastMessagePreview);
        Assert.Equal(1, inbox[0].UnreadCount);
        Assert.Equal(1, store.TotalDirectUnreadCount);
        Assert.Single(notifications);
        Assert.True(notifications[0].IsDirectMessage);

        // 3. SendDirectMessageAsync forces mention_all: false even if server echoes it back.
        Assert.True(await store.SendDirectMessageAsync("maya", "reply"));
        Assert.DoesNotContain("mention_all", handler.LastBody, StringComparison.Ordinal);
        Assert.All(store.GetDirectMessages("maya"), m => Assert.False(m.MentionAll));

        // 4. Opening DM clears unread without disconnecting voice; closing keeps voice alive.
        transport.ConnectionState = VoiceConnectionState.Connected;
        transport.ActiveChannelId = "ch1";
        store.OpenDirectConversation("maya");
        Assert.Equal("maya", store.FocusedDirectPeerIdentity);
        Assert.Equal(0, store.TotalDirectUnreadCount);
        store.CloseDirectConversation();
        Assert.Null(store.FocusedDirectPeerIdentity);
        Assert.Equal(0, transport.DisconnectCalls);

        // 5. Ignored user suppresses mention badge & notification.
        store.SetIgnoredIdentities(["spammer"]);
        store.NotifyChatMention = true;
        await store.HandleServerEventAsync(new ServerEvent(
            Id: 10,
            Type: "message_created",
            ChannelId: "ch1",
            Message: new MessageDto("m-spam", 10, "c-spam", "channel", "spammer", "@you", "plain", "2026-12-26T02:02:00Z",
                ChannelId: "ch1", MentionIdentities: ["you"])),
            uiContext: null,
            CancellationToken.None);
        Assert.Equal(0, store.GetChannelMentionUnreadCount("ch1"));
        Assert.Single(notifications);

        // 6. Non-ignored channel mention increments @ unread badge and raises notification when NotifyChatMention=true.
        await store.HandleServerEventAsync(new ServerEvent(
            Id: 11,
            Type: "message_created",
            ChannelId: "ch1",
            Message: new MessageDto("m-11", 11, "c-11", "channel", "maya", "@you ping", "plain", "2026-12-26T02:03:00Z",
                ChannelId: "ch1", MentionIdentities: ["you"])),
            uiContext: null,
            CancellationToken.None);
        Assert.Equal(1, store.GetChannelMentionUnreadCount("ch1"));
        Assert.Equal(2, notifications.Count);

        // 7. Disabling NotifyChatMention suppresses notifications.
        store.NotifyChatMention = false;
        await store.HandleServerEventAsync(new ServerEvent(
            Id: 12,
            Type: "message_created",
            ChannelId: "ch1",
            Message: new MessageDto("m-12", 12, "c-12", "channel", "maya", "@all ping", "plain", "2026-12-26T02:04:00Z",
                ChannelId: "ch1", MentionAll: true)),
            uiContext: null,
            CancellationToken.None);
        Assert.Equal(2, store.GetChannelMentionUnreadCount("ch1"));
        Assert.Equal(2, notifications.Count);

        // 8. Ignored snapshot returns isolated copy; inbox scope key changes on token swap without leaking raw token.
        IReadOnlySet<string> ignoredSnapshot = store.GetIgnoredIdentitiesSnapshot();
        Assert.Contains("spammer", ignoredSnapshot);
        string? scopeKey1 = store.GetDirectInboxScopeKey();
        Assert.NotNull(scopeKey1);
        Assert.DoesNotContain("join-jwt-123", scopeKey1, StringComparison.Ordinal);
        SetPrivateField(store, "_activeJoinToken", "join-jwt-456");
        string? scopeKey2 = store.GetDirectInboxScopeKey();
        Assert.NotNull(scopeKey2);
        Assert.NotEqual(scopeKey1, scopeKey2);
        Assert.DoesNotContain("join-jwt-456", scopeKey2, StringComparison.Ordinal);

        // 9. Full disconnect wipe clears DM inbox, threads, mention badges, focused DM peer, and inbox scope key.
        store.OpenDirectConversation("maya");
        Assert.Equal("maya", store.FocusedDirectPeerIdentity);
        await store.DisconnectAsync();
        Assert.Null(store.FocusedDirectPeerIdentity);
        Assert.Null(store.GetDirectInboxScopeKey());
        Assert.Empty(store.GetDirectConversationsSnapshot());
        Assert.Empty(store.GetDirectMessages("maya"));
        Assert.Equal(0, store.GetChannelMentionUnreadCount("ch1"));
    }

    [Fact]
    public async Task SessionStore_LoadDirectConversations_MutationGuardPreventsStaleOverwrite()
    {
        var tcs = new TaskCompletionSource<HttpResponseMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        var handler = new StubHttpHandler((req, _) =>
        {
            if (req.RequestUri!.PathAndQuery == "/api/v1/direct-messages")
            {
                return tcs.Task;
            }

            return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
        });

        using var http = new HttpClient(handler);
        var apiClient = new MumboApiClient("http://127.0.0.1:8080", http);
        var transport = new FakeVoiceTransport();
        using MumboSessionStore store = CreateConfiguredStore(transport, apiClient);

        Task<bool> inFlightGet = store.LoadDirectConversationsAsync();

        // Simulate a newer live SSE DM arriving while the GET is still in flight.
        await store.HandleServerEventAsync(new ServerEvent(
            Id: 0,
            Type: "direct_message_created",
            Message: new MessageDto("dm-live", 2, "c-live", "direct", "maya", "live message", "plain", "2026-12-26T02:05:00Z", RecipientIdentity: "you")),
            uiContext: null,
            CancellationToken.None);

        // Now resolve the stale GET with older data.
        tcs.SetResult(JsonResponse(new DirectConversationListResponse(
        [
            new DirectConversation("maya", "dm-old", 1, "stale message", "maya", "2026-12-26T01:00:00Z", 0, "Maya"),
        ])));

        bool merged = await inFlightGet;
        Assert.False(merged);

        IReadOnlyList<DirectConversation> inbox = store.GetDirectConversationsSnapshot();
        Assert.Single(inbox);
        Assert.Equal("live message", inbox[0].LastMessagePreview);
    }
}
