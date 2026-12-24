using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class MumboCoreTests
{
    private static Channel SampleChannel(string id, string? parentId, string name, int position) =>
        new(
            Id: id,
            ParentId: parentId,
            Name: name,
            Description: string.Empty,
            Position: position,
            MaxUsers: 0,
            RoomName: $"mumbo-{id}",
            CreatedAt: "2026-12-24T00:00:00Z");

    [Fact]
    public void NativeFfi_ReturnsVersionAndRoundtripsChannelTree()
    {
        Assert.Equal("0.1.0", MumboCoreNative.GetVersion());
        Assert.Null(MumboCoreNative.BuildChannelTreeJson(null));
        Assert.Null(MumboCoreNative.BuildChannelTreeJson("{invalid"));
        Assert.Null(MumboCoreNative.FlattenChannelTreeJson(null));
        Assert.Null(MumboCoreNative.FlattenChannelTreeJson("{invalid"));

        Channel[] channels =
        [
            SampleChannel("music", "root", "Music", 2),
            SampleChannel("general", "root", "General", 1),
            SampleChannel("lofi", "music", "Lo-Fi", 0),
            SampleChannel("root", null, "Root", 0),
            SampleChannel("orphan", "missing", "Orphan", 1),
        ];

        IReadOnlyList<ChannelNode> tree = MumboCoreNative.BuildChannelTree(channels);
        Assert.Equal(["root", "orphan"], tree.Select(n => n.Channel.Id).ToArray());
        Assert.Equal(["general", "music"], tree[0].Children.Select(n => n.Channel.Id).ToArray());
        Assert.Equal("lofi", tree[0].Children[1].Children[0].Channel.Id);

        IReadOnlyList<FlatChannelEntry> flat = MumboCoreNative.FlattenChannelTree(channels);
        Assert.Equal(
            [("root", 0), ("general", 1), ("music", 1), ("lofi", 2), ("orphan", 0)],
            flat.Select(e => (e.Channel.Id, e.Depth)).ToArray());
    }

    [Fact]
    public async Task ApiClient_ReadsServerInfoChannelsAndHandlesErrors()
    {
        var handler = new StubHttpMessageHandler(request =>
        {
            return (request.Method.Method, request.RequestUri?.AbsolutePath) switch
            {
                ("GET", "/healthz") => JsonResponse(HttpStatusCode.OK, new HealthResponse("ok")),
                ("GET", "/api/v1/server") => JsonResponse(
                    HttpStatusCode.OK,
                    new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", 2)),
                ("GET", "/api/v1/channels") => JsonResponse(
                    HttpStatusCode.OK,
                    new ChannelsResponse([
                        SampleChannel("root", null, "Root", 0),
                        SampleChannel("general", "root", "General", 1),
                    ])),
                ("DELETE", "/api/v1/channels/missing") => JsonResponse(
                    HttpStatusCode.NotFound,
                    new ApiErrorEnvelope(new ApiErrorDetail("not_found", "channel not found"))),
                _ => new HttpResponseMessage(HttpStatusCode.NotFound),
            };
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        HealthResponse health = await client.GetHealthAsync();
        Assert.Equal("ok", health.Status);

        ServerInfo info = await client.GetServerInfoAsync();
        Assert.Equal("Mumbo", info.Name);
        Assert.Equal(2, info.ChannelCount);

        IReadOnlyList<Channel> channels = await client.ListChannelsAsync();
        Assert.Equal(2, channels.Count);

        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(
            () => client.DeleteChannelAsync("missing"));
        Assert.Equal(HttpStatusCode.NotFound, ex.StatusCode);
        Assert.Equal("not_found", ex.ErrorCode);
    }

    [Fact]
    public async Task SessionStore_ConnectsFiltersJoinsAndControlsAudio()
    {
        var channels = new List<Channel>
        {
            SampleChannel("root", null, "Root", 0),
            SampleChannel("general", "root", "General", 1),
            SampleChannel("music", "root", "Music", 2),
            SampleChannel("lofi", "music", "Lo-Fi", 0),
        };

        var handler = new StubHttpMessageHandler(request =>
        {
            return (request.Method.Method, request.RequestUri?.AbsolutePath) switch
            {
                ("GET", "/healthz") => JsonResponse(HttpStatusCode.OK, new HealthResponse("ok")),
                ("GET", "/api/v1/server") => JsonResponse(
                    HttpStatusCode.OK,
                    new ServerInfo("Mumbo", "0.1.0", "1", "ws://127.0.0.1:7880", "root", channels.Count)),
                ("GET", "/api/v1/channels") => JsonResponse(HttpStatusCode.OK, new ChannelsResponse(channels)),
                ("POST", "/api/v1/channels/general/token") => JsonResponse(
                    HttpStatusCode.OK,
                    new JoinTokenResponse(
                        Url: "ws://127.0.0.1:7880",
                        Token: "fake-jwt",
                        ChannelId: "general",
                        RoomName: "mumbo-general",
                        Identity: "alice",
                        DisplayName: "Alice",
                        ExpiresAt: "2026-12-25T00:00:00Z")),
                _ => new HttpResponseMessage(HttpStatusCode.NotFound),
            };
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        var bookmarkStore = new InMemoryBookmarkStore();
        using var session = new MumboSessionStore(
            transport,
            bookmarkStore,
            url => new MumboApiClient(url, http));

        var bookmark = new ServerBookmark("dev", "Dev", "http://127.0.0.1:8080", "alice", "Alice");
        session.AddOrUpdateBookmark(bookmark);
        await session.ConnectAsync(bookmark);

        Assert.True(session.IsConnected);
        Assert.Equal("root", session.SelectedChannelId);
        Assert.Equal(4, session.FlatChannels.Count);

        session.SearchQuery = "lo-fi";
        Assert.Equal(["root", "music", "lofi"], session.FlatChannels.Select(e => e.Channel.Id).ToArray());

        session.SearchQuery = string.Empty;
        await session.JoinChannelAsync("general");
        Assert.Equal(VoiceConnectionState.Connected, session.VoiceState);
        Assert.Equal("general", session.ActiveChannelId);
        Assert.Single(session.Participants);

        await session.SetPushToTalkActiveAsync(true);
        Assert.True(session.IsTransmitting);
        Assert.True(session.Participants[0].IsSpeaking);

        await session.ToggleMuteAsync();
        Assert.True(session.IsMuted);
        Assert.False(session.IsTransmitting);

        await session.ToggleDeafenAsync();
        Assert.True(session.IsDeafened);
        Assert.True(session.IsMuted);

        await session.DisconnectAsync();
        Assert.False(session.IsConnected);
        Assert.Equal(VoiceConnectionState.Disconnected, session.VoiceState);
        Assert.Empty(session.Participants);
    }

    [Fact]
    public void GlobalHotkeyConfig_DefaultPttIsValid()
    {
        GlobalHotkeyConfig config = GlobalHotkeyConfig.DefaultPtt();
        Assert.True(config.IsValid);
        Assert.Equal("Ctrl+Shift+Space", config.DisplayLabel);
    }

    private static HttpResponseMessage JsonResponse<T>(HttpStatusCode statusCode, T payload) =>
        new(statusCode)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json"),
        };

    private sealed class StubHttpMessageHandler(Func<HttpRequestMessage, HttpResponseMessage> responder)
        : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            Task.FromResult(responder(request));
    }

    private sealed class InMemoryBookmarkStore : IBookmarkStore
    {
        private List<ServerBookmark> _items = [];

        public IReadOnlyList<ServerBookmark> Load() => _items.AsReadOnly();

        public void Save(IReadOnlyList<ServerBookmark> bookmarks) => _items = [.. bookmarks];
    }
}
