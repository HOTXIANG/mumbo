using System.Globalization;
using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class TypingIndicatorTests
{
    private static readonly JsonSerializerOptions JsonOptions = new(JsonSerializerDefaults.Web);

    private static void SetPrivateField(object target, string fieldName, object? value)
    {
        System.Reflection.FieldInfo field = target.GetType().GetField(
            fieldName,
            System.Reflection.BindingFlags.Instance | System.Reflection.BindingFlags.NonPublic)
            ?? throw new MissingFieldException(target.GetType().Name, fieldName);
        field.SetValue(target, value);
    }

    private sealed class StubHttpMessageHandler : HttpMessageHandler
    {
        private readonly Func<HttpRequestMessage, string?, HttpResponseMessage> _handler;

        public StubHttpMessageHandler(Func<HttpRequestMessage, string?, HttpResponseMessage> handler)
        {
            _handler = handler;
        }

        public List<(HttpMethod Method, Uri? Uri, string? Body, AuthenticationHeaderValue? Auth, CacheControlHeaderValue? CacheControl)> Requests { get; } = [];

        protected override async Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken)
        {
            string? body = request.Content is not null
                ? await request.Content.ReadAsStringAsync(cancellationToken).ConfigureAwait(false)
                : null;
            Requests.Add((request.Method, request.RequestUri, body, request.Headers.Authorization, request.Headers.CacheControl));
            return _handler(request, body);
        }
    }

    private sealed class FakeClock
    {
        public DateTimeOffset Now { get; set; } = new(2026, 12, 26, 12, 0, 0, TimeSpan.Zero);
        public DateTimeOffset GetNow() => Now;
        public void Advance(TimeSpan delta) => Now += delta;
    }

    private sealed class NoopVoiceTransport : IVoiceTransport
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

    // -------------------------------------------------------------------------
    // DTO JSON Round-Trips & ServerEvent Ephemeral ID Guard
    // -------------------------------------------------------------------------

    [Fact]
    public void TypingDtos_RoundTripExpectedJsonSchema()
    {
        var req = new SetTypingRequest(true);
        string reqJson = JsonSerializer.Serialize(req, JsonOptions);
        Assert.Contains("\"is_typing\":true", reqJson, StringComparison.Ordinal);

        string emptyReqJson = JsonSerializer.Serialize(new SetTypingRequest(null), JsonOptions);
        Assert.Equal("{}", emptyReqJson);

        const string statusJson = """
            {
              "scope": "direct",
              "peer_identity": "bob",
              "identity": "alice",
              "is_typing": true,
              "expires_at": "2026-12-26T12:00:06Z"
            }
            """;
        TypingStatusResponse? status = JsonSerializer.Deserialize<TypingStatusResponse>(statusJson, JsonOptions);
        Assert.NotNull(status);
        Assert.Equal("direct", status!.Scope);
        Assert.Equal("bob", status.PeerIdentity);
        Assert.Equal("alice", status.Identity);
        Assert.True(status.IsTyping);
        Assert.Equal("2026-12-26T12:00:06Z", status.ExpiresAt);

        const string payloadJson = """
            {
              "id": 0,
              "timestamp": "2026-12-26T12:00:00Z",
              "type": "typing_updated",
              "channel_id": "ch-1",
              "identity": "alice",
              "typing": {
                "scope": "channel",
                "identity": "alice",
                "channel_id": "ch-1",
                "is_typing": true,
                "expires_at": "2026-12-26T12:00:06Z",
                "updated_at": "2026-12-26T12:00:00Z",
                "display_name": "Alice",
                "has_avatar": true,
                "avatar_etag": "abc123"
              }
            }
            """;
        ServerEvent? ev = JsonSerializer.Deserialize<ServerEvent>(payloadJson, JsonOptions);
        Assert.NotNull(ev);
        Assert.Equal("typing_updated", ev!.Type);
        Assert.NotNull(ev.Typing);
        Assert.Equal("channel", ev.Typing!.Scope);
        Assert.Equal("alice", ev.Typing.Identity);
        Assert.Equal("ch-1", ev.Typing.ChannelId);
        Assert.Equal("Alice", ev.Typing.DisplayName);
        Assert.True(ev.Typing.HasAvatar);
        Assert.Equal("abc123", ev.Typing.AvatarETag);
    }

    [Fact]
    public void TryBuildServerEvent_AndSessionStoreGuard_NeverAdvanceLastEventIdForTypingUpdated()
    {
        const string channelJson = """
            {"id":0,"timestamp":"2026-12-26T12:00:00Z","type":"typing_updated","channel_id":"ch-1","typing":{"scope":"channel","identity":"alice","channel_id":"ch-1","is_typing":true,"updated_at":"2026-12-26T12:00:00Z"}}
            """;
        const string directJson = """
            {"id":0,"timestamp":"2026-12-26T12:00:00Z","type":"typing_updated","identity":"bob","typing":{"scope":"direct","identity":"bob","peer_identity":"me","is_typing":true,"updated_at":"2026-12-26T12:00:00Z"}}
            """;

        Assert.True(MumboApiClient.TryBuildServerEvent("typing_updated", eventId: null, [channelJson], out ServerEvent? chOmitted));
        Assert.False(chOmitted.HasWireEventId);
        Assert.Null(chOmitted.Id);
        Assert.False(MumboSessionStore.ShouldAdvanceLastEventId(chOmitted));

        Assert.True(MumboApiClient.TryBuildServerEvent("typing_updated", eventId: "0", [directJson], out ServerEvent? dmZero));
        Assert.False(dmZero.HasWireEventId);
        Assert.Null(dmZero.Id);
        Assert.False(MumboSessionStore.ShouldAdvanceLastEventId(dmZero));

        // Even if an intermediary injects a non-zero wire event ID, typing_updated MUST NOT advance _lastEventId.
        Assert.True(MumboApiClient.TryBuildServerEvent("typing_updated", eventId: "999", [channelJson], out ServerEvent? chInjected));
        Assert.False(MumboSessionStore.ShouldAdvanceLastEventId(chInjected));
        Assert.True(MumboApiClient.TryBuildServerEvent("typing_updated", eventId: "999", [directJson], out ServerEvent? dmInjected));
        Assert.False(MumboSessionStore.ShouldAdvanceLastEventId(dmInjected));

        // Sanity: ordinary channel message_created with positive wire ID still advances cursor.
        var normalMsg = new ServerEvent(Id: 42, Type: "message_created", HasWireEventId: true);
        Assert.True(MumboSessionStore.ShouldAdvanceLastEventId(normalMsg));
    }

    // -------------------------------------------------------------------------
    // API Client Tests
    // -------------------------------------------------------------------------

    [Fact]
    public async Task MumboApiClient_SetChannelTypingAsync_UsesBearerAuthAndEncodedPath()
    {
        var handler = new StubHttpMessageHandler((_, _) => new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(
                """{"scope":"channel","channel_id":"ch/1","identity":"me","is_typing":true,"expires_at":"2026-12-26T12:00:06Z"}""",
                Encoding.UTF8,
                "application/json"),
        });
        using var http = new HttpClient(handler);
        var client = new MumboApiClient("https://mumbo.example/", http);

        TypingStatusResponse resp = await client.SetChannelTypingAsync("ch/1", true, "jwt-token-123");

        Assert.Single(handler.Requests);
        var req = handler.Requests[0];
        Assert.Equal(HttpMethod.Post, req.Method);
        Assert.Equal("https://mumbo.example/api/v1/channels/ch%2F1/typing", req.Uri!.AbsoluteUri);
        Assert.Equal("Bearer", req.Auth?.Scheme);
        Assert.Equal("jwt-token-123", req.Auth?.Parameter);
        Assert.Contains("\"is_typing\":true", req.Body, StringComparison.Ordinal);
        Assert.Equal("channel", resp.Scope);
        Assert.True(resp.IsTyping);

        await Assert.ThrowsAsync<ArgumentException>(() => client.SetChannelTypingAsync("   ", true, "jwt"));
        await Assert.ThrowsAsync<MumboApiException>(() => client.SetChannelTypingAsync("ch-1", true, " "));
    }

    [Fact]
    public async Task MumboApiClient_SetDirectTypingAsync_SendsNoStoreAndBearerAuth()
    {
        var handler = new StubHttpMessageHandler((_, _) => new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new StringContent(
                """{"scope":"direct","peer_identity":"bob@example","identity":"me","is_typing":false}""",
                Encoding.UTF8,
                "application/json"),
        });
        using var http = new HttpClient(handler);
        var client = new MumboApiClient("https://mumbo.example/", http);

        TypingStatusResponse resp = await client.SetDirectTypingAsync("bob@example", false, "dm-jwt");

        Assert.Single(handler.Requests);
        var req = handler.Requests[0];
        Assert.Equal(HttpMethod.Post, req.Method);
        Assert.Equal("https://mumbo.example/api/v1/direct-messages/bob%40example/typing", req.Uri!.AbsoluteUri);
        Assert.Equal("Bearer", req.Auth?.Scheme);
        Assert.Equal("dm-jwt", req.Auth?.Parameter);
        Assert.NotNull(req.CacheControl);
        Assert.True(req.CacheControl!.NoStore);
        Assert.Contains("\"is_typing\":false", req.Body, StringComparison.Ordinal);
        Assert.Equal("direct", resp.Scope);
        Assert.False(resp.IsTyping);

        await Assert.ThrowsAsync<ArgumentException>(() => client.SetDirectTypingAsync("", true, "dm-jwt"));
        await Assert.ThrowsAsync<MumboApiException>(() => client.SetDirectTypingAsync("bob", true, ""));
    }

    // -------------------------------------------------------------------------
    // Tracker Tests
    // -------------------------------------------------------------------------

    [Fact]
    public void Tracker_EnforcesSelfIgnoredAndBidirectionalDmGuards()
    {
        var clock = new FakeClock();
        var tracker = new TypingIndicatorTracker(clock.GetNow);
        var ignored = new HashSet<string>(StringComparer.Ordinal) { "muted-user" };

        // Self ignored.
        Assert.False(tracker.ApplyEvent(
            new TypingUpdatedPayload("channel", "me", true, clock.Now.ToString("O"), ChannelId: "ch-1"),
            localIdentity: "me",
            isUserIgnored: ignored.Contains));

        // Ignored user dropped.
        Assert.False(tracker.ApplyEvent(
            new TypingUpdatedPayload("channel", "muted-user", true, clock.Now.ToString("O"), ChannelId: "ch-1"),
            localIdentity: "me",
            isUserIgnored: ignored.Contains));

        // Blank scope / blank channel_id / unknown scope rejected fail-closed.
        Assert.False(tracker.ApplyEvent(new TypingUpdatedPayload("", "alice", true, clock.Now.ToString("O"), ChannelId: "ch-1"), "me"));
        Assert.False(tracker.ApplyEvent(new TypingUpdatedPayload("room", "alice", true, clock.Now.ToString("O"), ChannelId: "ch-1"), "me"));
        Assert.False(tracker.ApplyEvent(new TypingUpdatedPayload("channel", "alice", true, clock.Now.ToString("O"), ChannelId: " "), "me"));

        // DM guard: missing localIdentity, missing peer_identity, or third-party pair all rejected.
        Assert.False(tracker.ApplyEvent(new TypingUpdatedPayload("direct", "bob", true, clock.Now.ToString("O"), PeerIdentity: "me"), localIdentity: null));
        Assert.False(tracker.ApplyEvent(new TypingUpdatedPayload("direct", "bob", true, clock.Now.ToString("O"), PeerIdentity: ""), localIdentity: "me"));
        Assert.False(tracker.ApplyEvent(new TypingUpdatedPayload("direct", "bob", true, clock.Now.ToString("O"), PeerIdentity: "charlie"), localIdentity: "me"));

        // Authorized DM accepted.
        Assert.True(tracker.ApplyEvent(
            new TypingUpdatedPayload("direct", "bob", true, clock.Now.ToString("O"), PeerIdentity: "me", DisplayName: "Bob", HasAvatar: false, AvatarETag: "ignored-etag"),
            localIdentity: "me",
            isUserIgnored: ignored.Contains));

        IReadOnlyList<TypingParticipant> dmTypers = tracker.GetActiveDirectTypers("bob");
        Assert.Single(dmTypers);
        Assert.Equal("bob", dmTypers[0].Identity);
        Assert.Equal("Bob", dmTypers[0].DisplayName);
        Assert.False(dmTypers[0].HasAvatar);
        Assert.Null(dmTypers[0].AvatarETag);

        // Channel and DM scopes are strictly isolated.
        Assert.Empty(tracker.GetActiveChannelTypers("bob"));
        Assert.Empty(tracker.GetActiveDirectTypers("alice"));
    }

    [Fact]
    public void Tracker_ClampsTtlAndDropsAlreadyExpiredPayloads()
    {
        var clock = new FakeClock();
        var tracker = new TypingIndicatorTracker(clock.GetNow);

        // Already expired on arrival -> rejected immediately (never extended).
        Assert.False(tracker.ApplyEvent(
            new TypingUpdatedPayload("channel", "expired", true, clock.Now.ToString("O"), ChannelId: "ch-1", ExpiresAt: clock.Now.AddSeconds(-1).ToString("O")),
            localIdentity: "me"));
        Assert.Empty(tracker.GetActiveChannelTypers("ch-1"));

        // Very short TTL (0.2s) -> clamped up to 2.0s.
        Assert.True(tracker.ApplyEvent(
            new TypingUpdatedPayload("channel", "short", true, clock.Now.ToString("O"), ChannelId: "ch-1", ExpiresAt: clock.Now.AddMilliseconds(200).ToString("O")),
            localIdentity: "me"));
        // Very long TTL (60s) -> clamped down to 10.0s.
        Assert.True(tracker.ApplyEvent(
            new TypingUpdatedPayload("channel", "long", true, clock.Now.ToString("O"), ChannelId: "ch-1", ExpiresAt: clock.Now.AddSeconds(60).ToString("O")),
            localIdentity: "me"));
        // Missing expires_at -> default 6.0s.
        Assert.True(tracker.ApplyEvent(
            new TypingUpdatedPayload("channel", "default", true, clock.Now.ToString("O"), ChannelId: "ch-1"),
            localIdentity: "me"));

        clock.Advance(TimeSpan.FromSeconds(1.5));
        Assert.Equal(3, tracker.GetActiveChannelTypers("ch-1").Count);

        clock.Advance(TimeSpan.FromSeconds(0.6)); // t = 2.1s -> short expired
        Assert.DoesNotContain(tracker.GetActiveChannelTypers("ch-1"), p => p.Identity == "short");

        clock.Advance(TimeSpan.FromSeconds(4.0)); // t = 6.1s -> default expired
        Assert.Single(tracker.GetActiveChannelTypers("ch-1"));
        Assert.Equal("long", tracker.GetActiveChannelTypers("ch-1")[0].Identity);

        clock.Advance(TimeSpan.FromSeconds(4.0)); // t = 10.1s -> long expired
        Assert.Empty(tracker.GetActiveChannelTypers("ch-1"));
    }

    [Fact]
    public void Tracker_AutoClearsOnMessage_FallbackNameOrder_DeterministicSort_AndClearAll()
    {
        var clock = new FakeClock();
        var tracker = new TypingIndicatorTracker(clock.GetNow);

        // Name fallback chain: alias -> payload -> presence -> history -> identity.
        tracker.ApplyEvent(new TypingUpdatedPayload("channel", "u-alias", true, clock.Now.ToString("O"), ChannelId: "ch-1", DisplayName: "PayloadA"), "me");
        tracker.ApplyEvent(new TypingUpdatedPayload("channel", "u-payload", true, clock.Now.AddSeconds(1).ToString("O"), ChannelId: "ch-1", DisplayName: "PayloadB"), "me");
        tracker.ApplyEvent(new TypingUpdatedPayload("channel", "u-presence", true, clock.Now.AddSeconds(2).ToString("O"), ChannelId: "ch-1"), "me");
        tracker.ApplyEvent(new TypingUpdatedPayload("channel", "u-history", true, clock.Now.AddSeconds(2).ToString("O"), ChannelId: "ch-1"), "me");
        tracker.ApplyEvent(new TypingUpdatedPayload("channel", "u-raw", true, clock.Now.AddSeconds(2).ToString("O"), ChannelId: "ch-1"), "me");

        IReadOnlyList<TypingParticipant> active = tracker.GetActiveChannelTypers(
            "ch-1",
            aliasProvider: id => id == "u-alias" ? "My Alias" : null,
            presenceNameProvider: id => id is "u-alias" or "u-payload" or "u-presence" ? "Presence Name" : null,
            historyNameProvider: id => id == "u-raw" ? null : "History Name");

        // Sort: updated_at DESC, DisplayName ASC, Identity ASC.
        Assert.Equal(["u-history", "u-presence", "u-raw", "u-payload", "u-alias"], active.Select(p => p.Identity).ToArray());
        Assert.Equal("My Alias", active.Single(p => p.Identity == "u-alias").DisplayName);
        Assert.Equal("PayloadB", active.Single(p => p.Identity == "u-payload").DisplayName);
        Assert.Equal("Presence Name", active.Single(p => p.Identity == "u-presence").DisplayName);
        Assert.Equal("History Name", active.Single(p => p.Identity == "u-history").DisplayName);
        Assert.Equal("u-raw", active.Single(p => p.Identity == "u-raw").DisplayName);

        // Auto-clear single sender.
        Assert.True(tracker.ClearSenderForChannel("ch-1", "u-alias"));
        Assert.DoesNotContain(tracker.GetActiveChannelTypers("ch-1"), p => p.Identity == "u-alias");

        // Disconnect wipe clears both channel and DM entries.
        tracker.ApplyEvent(new TypingUpdatedPayload("direct", "bob", true, clock.Now.ToString("O"), PeerIdentity: "me"), "me");
        Assert.Single(tracker.GetActiveDirectTypers("bob"));
        tracker.ClearAll();
        Assert.Empty(tracker.GetActiveChannelTypers("ch-1"));
        Assert.Empty(tracker.GetActiveDirectTypers("bob"));
    }

    // -------------------------------------------------------------------------
    // Emitter Tests
    // -------------------------------------------------------------------------

    [Fact]
    public void Emitter_SendsStartHeartbeatAndSingleStopOnAllTriggers()
    {
        var clock = new FakeClock();
        var calls = new List<(TypingTarget Target, bool IsTyping)>();
        using var emitter = new TypingComposerEmitter(
            (target, isTyping, _) =>
            {
                calls.Add((target, isTyping));
                return Task.CompletedTask;
            },
            clock.GetNow,
            enableBackgroundTimers: false);

        var ch1 = new TypingTarget(IsDirect: false, "ch-1");
        var dmBob = new TypingTarget(IsDirect: true, "bob");

        // First non-empty edit -> immediate true.
        emitter.OnTextChanged(ch1, "H");
        Assert.Equal([(ch1, true)], calls);

        // Subsequent edit before 3.0s -> no extra start.
        clock.Advance(TimeSpan.FromSeconds(1.0));
        emitter.OnTextChanged(ch1, "He");
        Assert.Single(calls);

        // After 3.0s -> heartbeat true.
        clock.Advance(TimeSpan.FromSeconds(2.1));
        emitter.Tick();
        Assert.Equal(2, calls.Count);
        Assert.Equal((ch1, true), calls[1]);

        // Clearing to empty -> immediate false; repeat empty -> no duplicate stop spam.
        emitter.OnTextChanged(ch1, "");
        emitter.OnTextChanged(ch1, "   ");
        emitter.OnLostFocus();
        Assert.Equal(3, calls.Count);
        Assert.Equal((ch1, false), calls[2]);

        // Switch target mid-typing -> stop old, start new.
        emitter.OnTextChanged(ch1, "abc");
        emitter.OnTextChanged(dmBob, "hi");
        Assert.Equal((ch1, true), calls[3]);
        Assert.Equal((ch1, false), calls[4]);
        Assert.Equal((dmBob, true), calls[5]);

        // Send message -> immediate false; second send -> no duplicate stop.
        emitter.OnMessageSent();
        emitter.OnMessageSent();
        Assert.Equal(7, calls.Count);
        Assert.Equal((dmBob, false), calls[6]);

        // Idle timeout at 4.0s -> immediate false.
        emitter.OnTextChanged(dmBob, "waiting");
        clock.Advance(TimeSpan.FromSeconds(3.9));
        emitter.Tick(); // heartbeat at 3.9s (since >= 3.0s), NOT idle stop
        Assert.Equal((dmBob, true), calls[^1]);
        clock.Advance(TimeSpan.FromSeconds(0.2)); // 4.1s idle
        emitter.Tick();
        Assert.Equal((dmBob, false), calls[^1]);
    }

    // -------------------------------------------------------------------------
    // Formatter & SessionStore Integration Tests
    // -------------------------------------------------------------------------

    [Fact]
    public void SummaryFormatter_FormatsChineseAndEnglishAndSlicesMaxThreeAvatars()
    {
        var zh = new CultureInfo("zh-CN");
        var en = new CultureInfo("en-US");

        Assert.Equal("Alice 正在输入…", TypingSummaryFormatter.Format(["Alice"], zh));
        Assert.Equal("Alice、Bob 正在输入…", TypingSummaryFormatter.Format(["Alice", "Bob"], zh));
        Assert.Equal("Alice、Bob 等 4 人正在输入…", TypingSummaryFormatter.Format(["Alice", "Bob", "Carol", "Dave"], zh));

        Assert.Equal("Alice is typing…", TypingSummaryFormatter.Format(["Alice"], en));
        Assert.Equal("Alice and Bob are typing…", TypingSummaryFormatter.Format(["Alice", "Bob"], en));
        Assert.Equal("Alice, Bob, and 2 more are typing…", TypingSummaryFormatter.Format(["Alice", "Bob", "Carol", "Dave"], en));

        DateTimeOffset now = DateTimeOffset.UtcNow;
        var four = Enumerable.Range(1, 4)
            .Select(i => new TypingParticipant($"u{i}", $"User{i}", true, null, now, now.AddSeconds(6)))
            .ToArray();
        TypingAvatarSlice slice = TypingSummaryFormatter.SliceAvatars(four);
        Assert.Equal(3, slice.Visible.Count);
        Assert.Equal(1, slice.OverflowCount);
    }

    [Fact]
    public async Task SessionStore_HandlesTypingUpdatedAndAutoClearsOnIncomingMessage()
    {
        using var store = new MumboSessionStore(new NoopVoiceTransport());
        SetPrivateField(store, "_activeBookmark", new ServerBookmark("b1", "Local", "https://mumbo.example", "me", "Me"));
        store.SocialAliasProvider = id => id == "alice" ? "Ali Alias" : null;

        int typingNotifications = 0;
        store.PropertyChanged += (_, e) =>
        {
            if (e.PropertyName == "TypingIndicators")
            {
                typingNotifications++;
            }
        };

        DateTimeOffset now = DateTimeOffset.UtcNow;
        await store.HandleServerEventAsync(new ServerEvent(
            Id: null,
            Type: "typing_updated",
            ChannelId: "ch-1",
            Identity: "alice",
            Typing: new TypingUpdatedPayload(
                Scope: "channel",
                Identity: "alice",
                IsTyping: true,
                UpdatedAt: now.ToString("O"),
                ChannelId: "ch-1",
                ExpiresAt: now.AddSeconds(6).ToString("O"),
                DisplayName: "Alice",
                HasAvatar: true,
                AvatarETag: "etag1")),
            uiContext: null,
            CancellationToken.None);

        IReadOnlyList<TypingParticipant> active = store.GetActiveTypingEntries("ch-1", directPeerIdentity: null);
        Assert.Single(active);
        Assert.Equal("Ali Alias", active[0].DisplayName);
        Assert.Equal(1, typingNotifications);

        // Incoming message from Alice auto-clears her channel typing state.
        await store.HandleServerEventAsync(new ServerEvent(
            Id: 10,
            Type: "message_created",
            ChannelId: "ch-1",
            Identity: "alice",
            Message: new MessageDto(
                "m1", 1, "c1", "channel", "alice", "hello", "plain", now.ToString("O"),
                ChannelId: "ch-1",
                SenderDisplayName: "Alice")),
            uiContext: null,
            CancellationToken.None);

        Assert.Empty(store.GetActiveTypingEntries("ch-1", directPeerIdentity: null));
        Assert.Equal(2, typingNotifications);

        // Disconnect wipes DM & channel typing entries.
        await store.HandleServerEventAsync(new ServerEvent(
            Id: null,
            Type: "typing_updated",
            Identity: "bob",
            Typing: new TypingUpdatedPayload(
                Scope: "direct",
                Identity: "bob",
                IsTyping: true,
                UpdatedAt: now.ToString("O"),
                PeerIdentity: "me",
                ExpiresAt: now.AddSeconds(6).ToString("O"),
                DisplayName: "Bob")),
            uiContext: null,
            CancellationToken.None);

        Assert.Single(store.GetActiveTypingEntries(channelId: null, directPeerIdentity: "bob"));
        await store.DisconnectAsync();
        Assert.Empty(store.GetActiveTypingEntries(channelId: null, directPeerIdentity: "bob"));
    }

    [Fact]
    public async Task SessionStore_SendTypingAsync_BlocksSelfDirectAndRoutesAuthorizedRequests()
    {
        var handler = new StubHttpMessageHandler((req, _) =>
        {
            string body = req.RequestUri!.AbsolutePath.Contains("/direct-messages/", StringComparison.Ordinal)
                ? """{"scope":"direct","peer_identity":"bob","identity":"me","is_typing":true}"""
                : """{"scope":"channel","channel_id":"ch-1","identity":"me","is_typing":true}""";
            return new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent(body, Encoding.UTF8, "application/json"),
            };
        });
        using var http = new HttpClient(handler);
        var client = new MumboApiClient("https://mumbo.example/", http);
        using var store = new MumboSessionStore(new NoopVoiceTransport());
        SetPrivateField(store, "_apiClient", client);
        SetPrivateField(store, "_activeJoinToken", "jwt-abc");
        SetPrivateField(store, "_activeBookmark", new ServerBookmark("b1", "Local", "https://mumbo.example", "me", "Me"));

        // Self-DM typing MUST NOT send an HTTP request.
        await store.SendTypingAsync(true, channelId: null, directPeerIdentity: "me");
        Assert.Empty(handler.Requests);

        await store.SendTypingAsync(true, channelId: "ch-1", directPeerIdentity: null);
        await store.SendTypingAsync(true, channelId: null, directPeerIdentity: "bob");

        Assert.Equal(2, handler.Requests.Count);
        Assert.Equal("https://mumbo.example/api/v1/channels/ch-1/typing", handler.Requests[0].Uri!.AbsoluteUri);
        Assert.Equal("https://mumbo.example/api/v1/direct-messages/bob/typing", handler.Requests[1].Uri!.AbsoluteUri);
        Assert.NotNull(handler.Requests[1].CacheControl);
        Assert.True(handler.Requests[1].CacheControl!.NoStore);
    }
}
