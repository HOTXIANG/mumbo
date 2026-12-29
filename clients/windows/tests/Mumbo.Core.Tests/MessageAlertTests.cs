using System.Net;
using System.Reflection;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class MessageAlertTests
{
    private const string ServerUrl = "http://127.0.0.1:8080";

    private static readonly MessageAlertContext Alerting = new(
        NotificationsEnabled: true,
        IsMentionOrDirectMessage: true,
        IsNewMessage: true,
        IsOwnMessage: false,
        IsSenderIgnored: false,
        IsConversationOpen: false,
        IsWindowActive: true);

    [Fact]
    public void ShouldAlert_SkipsEveryExcludedCase()
    {
        Assert.True(MessageAlertPolicy.ShouldAlert(Alerting));
        Assert.False(MessageAlertPolicy.ShouldAlert(Alerting with { NotificationsEnabled = false }));
        Assert.False(MessageAlertPolicy.ShouldAlert(Alerting with { IsMentionOrDirectMessage = false }));
        Assert.False(MessageAlertPolicy.ShouldAlert(Alerting with { IsNewMessage = false }));
        Assert.False(MessageAlertPolicy.ShouldAlert(Alerting with { IsOwnMessage = true }));
        Assert.False(MessageAlertPolicy.ShouldAlert(Alerting with { IsSenderIgnored = true }));
    }

    [Theory]
    [InlineData(true, true, false)]
    [InlineData(true, false, true)]
    [InlineData(false, true, true)]
    [InlineData(false, false, true)]
    public void ShouldAlert_SkipsOnlyTheConversationBeingRead(bool isOpen, bool isActive, bool expected) =>
        Assert.Equal(
            expected,
            MessageAlertPolicy.ShouldAlert(Alerting with { IsConversationOpen = isOpen, IsWindowActive = isActive }));

    [Fact]
    public void Text_NamesTheSenderAndCanHideTheMessage()
    {
        Assert.Equal("Maya", MessageAlertPolicy.FormatTitle("Maya", isDirectMessage: true, isMentionAll: false, null));
        Assert.Equal("Maya mentioned you in #lobby", MessageAlertPolicy.FormatTitle("Maya", false, false, "lobby"));
        Assert.Equal("Maya mentioned everyone in #lobby", MessageAlertPolicy.FormatTitle("Maya", false, true, "lobby"));

        Assert.Equal("see you there", MessageAlertPolicy.FormatBody(" see\nyou  there ", false, showMessageText: true));
        Assert.Equal("New message", MessageAlertPolicy.FormatBody("see you there", true, showMessageText: false));
        Assert.Equal("Sent an image", MessageAlertPolicy.FormatBody(" ", true, showMessageText: true));

        string cut = MessageAlertPolicy.FormatBody(new string('a', 199) + "😀 tail", false, showMessageText: true);
        Assert.Equal(new string('a', 199) + "…", cut);
    }

    [Fact]
    public void Target_RoundTripsThroughArgumentsAndRedactsLogs()
    {
        var target = new MessageAlertTarget(ServerUrl, IsDirectMessage: true, "maya");
        Assert.Equal(target, MessageAlertTarget.FromArguments(new Dictionary<string, string>(target.ToArguments())));
        Assert.Null(MessageAlertTarget.FromArguments(null));
        Assert.Null(MessageAlertTarget.FromArguments(new Dictionary<string, string> { ["kind"] = "direct" }));

        string text = new MessageAlert(target, "Maya", "secret plan").ToString();
        Assert.DoesNotContain("secret", text, StringComparison.Ordinal);
        Assert.DoesNotContain("maya", text, StringComparison.OrdinalIgnoreCase);
    }

    [Fact]
    public async Task Session_RaisesOneAlertPerDirectMessage()
    {
        using MumboSessionStore store = CreateStore(out List<MessageAlert> alerts);

        await ReceiveDirectAsync(store, "dm-1", "maya", "you", "hello");
        await ReceiveDirectAsync(store, "dm-1", "maya", "you", "hello");
        await ReceiveDirectAsync(store, "dm-1", "maya", "you", "edited by a replay");

        MessageAlert alert = Assert.Single(alerts);
        Assert.Equal("maya", alert.Title);
        Assert.Equal("hello", alert.Body);
        Assert.True(alert.Target.IsDirectMessage);
        Assert.Equal("maya", alert.Target.ConversationId);
        Assert.True(store.CanOpenAlertTarget(alert.Target));
        Assert.False(store.CanOpenAlertTarget(alert.Target with { ServerKey = "http://other.example/" }));
    }

    [Fact]
    public async Task Session_FollowsWindowFocusTogglesAndIgnoreList()
    {
        using MumboSessionStore store = CreateStore(out List<MessageAlert> alerts);
        store.OpenDirectConversation("maya");

        await ReceiveDirectAsync(store, "dm-1", "maya", "you", "being read");
        Assert.Empty(alerts);

        store.IsMainWindowActive = false;
        await ReceiveDirectAsync(store, "dm-2", "maya", "you", "minimized");
        Assert.Equal("minimized", Assert.Single(alerts).Body);

        store.ShowMessageTextInAlerts = false;
        await ReceiveDirectAsync(store, "dm-3", "maya", "you", "private");
        Assert.Equal("New message", alerts[^1].Body);

        await ReceiveDirectAsync(store, "dm-4", "you", "maya", "from my other device");
        store.SetIgnoredIdentities(["maya"]);
        await ReceiveDirectAsync(store, "dm-5", "maya", "you", "ignored");
        store.SetIgnoredIdentities([]);
        store.NotifyChatMention = false;
        await ReceiveDirectAsync(store, "dm-6", "maya", "you", "turned off");
        Assert.Equal(2, alerts.Count);
    }

    [Fact]
    public async Task Session_AlertsForMentionsButNotOtherChannelMessages()
    {
        using MumboSessionStore store = CreateStore(out List<MessageAlert> alerts);

        await ReceiveChannelAsync(store, "m-1", "maya", "hello all");
        Assert.Empty(alerts);

        await ReceiveChannelAsync(store, "m-2", "maya", "@you ping", "you");
        await ReceiveChannelAsync(store, "m-2", "maya", "@you ping", "you");
        await ReceiveChannelAsync(store, "m-3", "you", "@you note to self", "you");

        MessageAlert alert = Assert.Single(alerts);
        Assert.StartsWith("maya mentioned you", alert.Title, StringComparison.Ordinal);
        Assert.False(alert.Target.IsDirectMessage);
        Assert.Equal("ch1", alert.Target.ConversationId);

        // The channel is not in the channel list, as after it was deleted.
        Assert.False(store.CanOpenAlertTarget(alert.Target));
    }

    private static MumboSessionStore CreateStore(out List<MessageAlert> alerts)
    {
        var store = new MumboSessionStore(new MockVoiceTransport());
        var http = new HttpClient(new NotFoundHandler());
        SetPrivateField(store, "_apiClient", new MumboApiClient(ServerUrl, http));
        SetPrivateField(store, "_activeJoinToken", "join-token");
        SetPrivateField(store, "_activeBookmark", new ServerBookmark("srv1", "Test", ServerUrl, "you", "You"));

        var raised = new List<MessageAlert>();
        store.MessageAlertRaised += (_, alert) => raised.Add(alert);
        alerts = raised;
        return store;
    }

    private static Task ReceiveDirectAsync(MumboSessionStore store, string id, string sender, string recipient, string body) =>
        store.HandleServerEventAsync(
            new ServerEvent(
                Id: 0,
                Type: "direct_message_created",
                Message: new MessageDto(id, 1, $"c-{id}", "direct", sender, body, "plain", "2026-12-26T02:01:00Z", RecipientIdentity: recipient)),
            uiContext: null,
            CancellationToken.None);

    private static Task ReceiveChannelAsync(MumboSessionStore store, string id, string sender, string body, params string[] mentions) =>
        store.HandleServerEventAsync(
            new ServerEvent(
                Id: 1,
                Type: "message_created",
                ChannelId: "ch1",
                Message: new MessageDto(id, 1, $"c-{id}", "channel", sender, body, "plain", "2026-12-26T02:01:00Z", ChannelId: "ch1", MentionIdentities: mentions)),
            uiContext: null,
            CancellationToken.None);

    private static void SetPrivateField(MumboSessionStore store, string name, object value) =>
        typeof(MumboSessionStore).GetField(name, BindingFlags.NonPublic | BindingFlags.Instance)!.SetValue(store, value);

    private sealed class NotFoundHandler : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
    }
}
