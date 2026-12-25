using System.Net;
using System.Reflection;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class AclMoveClientTests
{
    private const string FakeJwt = "eyJhbGciOiJIUzI1NiJ9.synthetic-join-jwt.signature";
    private const string FakeAdminJwt = "eyJhbGciOiJIUzI1NiJ9.synthetic-admin-jwt.signature";
    private const string FakePassword = "SuperSecretChannelPassword!42";

    [Fact]
    public void EffectivePermissions_DefaultsMoveToFalseWhenOmittedByOlderServers()
    {
        const string legacyJson = """
            {
              "traverse": true,
              "enter": true,
              "speak": true,
              "text_message": true,
              "screen_share": false,
              "screen_share_audio": false,
              "camera": false,
              "write_acl": false
            }
            """;

        EffectivePermissions? legacy = JsonSerializer.Deserialize<EffectivePermissions>(legacyJson);
        Assert.NotNull(legacy);
        Assert.True(legacy.Enter);
        Assert.False(legacy.Move);

        const string modernJson = """
            {
              "traverse": true,
              "enter": true,
              "speak": true,
              "text_message": true,
              "screen_share": true,
              "screen_share_audio": false,
              "camera": false,
              "write_acl": false,
              "move": true
            }
            """;

        EffectivePermissions? modern = JsonSerializer.Deserialize<EffectivePermissions>(modernJson);
        Assert.NotNull(modern);
        Assert.True(modern.Move);
    }

    [Fact]
    public void MoveChannelParticipantRequest_SerializesStrictOpenApiFieldsAndRedactsPasswordInToString()
    {
        var req = new MoveChannelParticipantRequest(
            TargetChannelId: "ops",
            Reason: null,
            Password: FakePassword);

        string json = JsonSerializer.Serialize(req);
        using var doc = JsonDocument.Parse(json);
        var names = doc.RootElement.EnumerateObject().Select(p => p.Name).OrderBy(n => n).ToList();
        Assert.Equal(["password", "target_channel_id"], names);
        Assert.DoesNotContain("identity", names);
        Assert.DoesNotContain("reason", names);

        string display = req.ToString();
        Assert.DoesNotContain(FakePassword, display);
        Assert.Contains("[REDACTED]", display);
    }

    [Fact]
    public async Task MoveChannelParticipantAsync_UsesHeaderOnlyBearerAuthAndParsesMoveModes()
    {
        HttpRequestMessage? captured = null;
        string? capturedBody = null;
        int callCount = 0;

        using var handler = new StubHttpMessageHandler(async (req, _) =>
        {
            callCount++;
            captured = req;
            capturedBody = req.Content is null ? null : await req.Content.ReadAsStringAsync();

            string mode = callCount == 1 ? "sfu_move" : "rpc_switch";
            string payload = $$"""
                {
                  "room_name": "mumbo-lobby",
                  "identity": "maya",
                  "action": "move",
                  "ok": true,
                  "target_channel_id": "ops",
                  "destination_room": "mumbo-ops",
                  "move_mode": "{{mode}}",
                  "request_id": "req-123"
                }
                """;
            return JsonResponse(HttpStatusCode.OK, payload);
        });

        var client = new MumboApiClient("https://voice.example.test", new HttpClient(handler));
        var request = new MoveChannelParticipantRequest("ops", Reason: "Team sync", Password: FakePassword);

        MoveChannelParticipantResponse first = await client.MoveChannelParticipantAsync(
            "lobby/main", "maya user", request, FakeJwt);
        Assert.Equal("sfu_move", first.MoveMode);
        Assert.True(first.Ok);
        Assert.Equal("ops", first.TargetChannelId);
        Assert.Equal("mumbo-ops", first.DestinationRoom);

        Assert.NotNull(captured);
        Assert.Equal(HttpMethod.Post, captured!.Method);
        Assert.Equal("/api/v1/channels/lobby%2Fmain/participants/maya%20user/move", captured.RequestUri!.AbsolutePath);
        Assert.Equal(string.Empty, captured.RequestUri.Query);
        Assert.Equal("Bearer", captured.Headers.Authorization?.Scheme);
        Assert.Equal(FakeJwt, captured.Headers.Authorization?.Parameter);
        Assert.False(captured.Headers.Contains("X-Mumbo-Identity"));
        Assert.True(captured.Headers.CacheControl?.NoStore == true);

        Assert.NotNull(capturedBody);
        using var bodyDoc = JsonDocument.Parse(capturedBody!);
        Assert.Equal(["password", "reason", "target_channel_id"],
            bodyDoc.RootElement.EnumerateObject().Select(p => p.Name).OrderBy(n => n).ToList());

        MoveChannelParticipantResponse second = await client.MoveChannelParticipantAsync(
            "lobby", "maya", new MoveChannelParticipantRequest("ops"), FakeJwt);
        Assert.Equal("rpc_switch", second.MoveMode);
    }

    [Fact]
    public async Task MoveChannelParticipantAsync_RedactsJwtAndPasswordFromApiErrors()
    {
        using var handler = new StubHttpMessageHandler((_, _) =>
        {
            string body = $$"""
                {"error":{"code":"invalid_channel_password","message":"Rejected password {{FakePassword}} for token {{FakeJwt}}"} }
                """;
            return Task.FromResult(JsonResponse(HttpStatusCode.Forbidden, body));
        });

        var client = new MumboApiClient("https://voice.example.test", new HttpClient(handler));
        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.MoveChannelParticipantAsync(
                "lobby",
                "maya",
                new MoveChannelParticipantRequest("ops", Password: FakePassword),
                FakeJwt));

        Assert.Equal(HttpStatusCode.Forbidden, ex.StatusCode);
        Assert.Equal("invalid_channel_password", ex.ErrorCode);
        Assert.DoesNotContain(FakePassword, ex.Message);
        Assert.DoesNotContain(FakeJwt, ex.Message);
        Assert.Contains("[REDACTED]", ex.Message);
    }

    [Theory]
    [InlineData(400, "invalid_channel_id", "Invalid source or target channel.")]
    [InlineData(400, "invalid_identity", "Invalid participant identity.")]
    [InlineData(400, "invalid_reason", "Move reason must be 256 characters or fewer.")]
    [InlineData(401, "unauthorized", "Your voice session expired. Rejoin a channel and try again.")]
    [InlineData(403, "move_permission_denied", "You need Move permission on both the source and target channels.")]
    [InlineData(403, "permission_denied", "That participant does not have permission to enter the target channel.")]
    [InlineData(403, "user_deactivated", "That account is deactivated and cannot be moved.")]
    [InlineData(403, "channel_password_required", "Target channel requires a password.")]
    [InlineData(403, "invalid_channel_password", "Incorrect target channel password.")]
    [InlineData(404, "channel_not_found", "Target channel was not found.")]
    [InlineData(404, "participant_not_found", "Participant is no longer in the source channel.")]
    [InlineData(409, "channel_full", "Target channel is full.")]
    [InlineData(409, "rpc_switch_rejected", "The participant's client rejected the channel switch.")]
    [InlineData(429, "rate_limited", "Too many move requests. Please wait a moment and try again.")]
    [InlineData(501, "livekit_rpc_unsupported", "Server does not support moving participants in this mode.")]
    [InlineData(502, "livekit_error", "Media server error while moving participant.")]
    [InlineData(503, "auth_unavailable", "Server is temporarily unavailable. Please try again.")]
    [InlineData(503, "livekit_unavailable", "Server is temporarily unavailable. Please try again.")]
    [InlineData(504, "rpc_timeout", "Move timed out waiting for the participant's client.")]
    public void DescribeMoveError_MapsAllContractErrorCodes(int status, string code, string expected)
    {
        Assert.Equal(expected, ParticipantMoveResolver.DescribeMoveError(status, code));
    }

    [Fact]
    public async Task MoveParticipantAsync_ModeratorWithoutJoinToken_FallsBackToAdminMoveWithoutErrorFlash()
    {
        var paths = new List<string>();
        using var handler = new StubHttpMessageHandler((req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            paths.Add(path);
            if (path == "/api/v1/admin/rooms/mumbo-lobby/participants/maya/move")
            {
                Assert.Equal(FakeAdminJwt, req.Headers.Authorization?.Parameter);
                return Task.FromResult(JsonResponse(
                    HttpStatusCode.OK,
                    """{"room_name":"mumbo-lobby","identity":"maya","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"sfu_move"}"""));
            }

            if (path == "/api/v1/channels")
            {
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, ChannelsJson));
            }

            if (path == "/api/v1/presence")
            {
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, """{"participants":[]}"""));
            }

            return Task.FromResult(JsonResponse(HttpStatusCode.NotFound, """{"error":{"code":"not_found","message":"nope"}}"""));
        });

        using var store = CreateConnectedStore(handler, joinToken: null);
        store.SetModeratorSession(FakeAdminJwt, csrfToken: "csrf-1", canModerate: true);
        var toasts = CaptureToasts(store);

        ParticipantMoveResult result = await store.MoveParticipantAsync("lobby", "ops", "maya");

        Assert.True(result.Succeeded);
        Assert.True(result.UsedAdminFallback);
        Assert.Contains("/api/v1/admin/rooms/mumbo-lobby/participants/maya/move", paths);
        Assert.DoesNotContain(paths, p => p.StartsWith("/api/v1/channels/lobby/participants/", StringComparison.Ordinal));
        Assert.DoesNotContain(toasts, t => t.Severity == ToastSeverity.Error);
        Assert.Contains(toasts, t => t.Severity == ToastSeverity.Success);
    }

    [Fact]
    public async Task MoveParticipantAsync_ModeratorOn403MovePermissionDenied_FallsBackToAdminMoveWithoutErrorFlash()
    {
        var paths = new List<string>();
        using var handler = new StubHttpMessageHandler((req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            paths.Add(path);
            if (path == "/api/v1/channels/lobby/participants/maya/move")
            {
                return Task.FromResult(JsonResponse(
                    HttpStatusCode.Forbidden,
                    """{"error":{"code":"move_permission_denied","message":"missing move ACL"}}"""));
            }

            if (path == "/api/v1/admin/rooms/mumbo-lobby/participants/maya/move")
            {
                return Task.FromResult(JsonResponse(
                    HttpStatusCode.OK,
                    """{"room_name":"mumbo-lobby","identity":"maya","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"rpc_switch"}"""));
            }

            if (path == "/api/v1/channels")
            {
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, ChannelsJson));
            }

            if (path == "/api/v1/presence")
            {
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, """{"participants":[]}"""));
            }

            return Task.FromResult(JsonResponse(HttpStatusCode.NotFound, """{"error":{"code":"not_found","message":"nope"}}"""));
        });

        using var store = CreateConnectedStore(handler, joinToken: FakeJwt);
        store.SetModeratorSession(FakeAdminJwt, canModerate: true);
        var toasts = CaptureToasts(store);

        ParticipantMoveResult result = await store.MoveParticipantAsync("lobby", "ops", "maya");

        Assert.True(result.Succeeded);
        Assert.True(result.UsedAdminFallback);
        Assert.Equal("rpc_switch", result.MoveMode);
        Assert.Contains("/api/v1/channels/lobby/participants/maya/move", paths);
        Assert.Contains("/api/v1/admin/rooms/mumbo-lobby/participants/maya/move", paths);
        Assert.DoesNotContain(toasts, t => t.Severity == ToastSeverity.Error);
    }

    [Fact]
    public async Task MoveParticipantAsync_PasswordRequired_ReturnsPromptSignalWithoutErrorToast()
    {
        using var handler = new StubHttpMessageHandler((req, _) =>
        {
            if (req.RequestUri!.AbsolutePath == "/api/v1/channels/lobby/participants/maya/move")
            {
                return Task.FromResult(JsonResponse(
                    HttpStatusCode.Forbidden,
                    """{"error":{"code":"channel_password_required","message":"password required"}}"""));
            }

            return Task.FromResult(JsonResponse(HttpStatusCode.NotFound, """{"error":{"code":"not_found","message":"nope"}}"""));
        });

        using var store = CreateConnectedStore(handler, joinToken: FakeJwt);
        var toasts = CaptureToasts(store);

        ParticipantMoveResult result = await store.MoveParticipantAsync("lobby", "ops", "maya");

        Assert.False(result.Succeeded);
        Assert.True(result.RequiresPassword);
        Assert.False(result.IsInvalidPassword);
        Assert.Empty(toasts);
    }

    [Fact]
    public async Task MoveParticipantAsync_NonModeratorOn403MovePermissionDenied_SurfacesErrorWithoutAdminFallback()
    {
        var paths = new List<string>();
        using var handler = new StubHttpMessageHandler((req, _) =>
        {
            paths.Add(req.RequestUri!.AbsolutePath);
            return Task.FromResult(JsonResponse(
                HttpStatusCode.Forbidden,
                """{"error":{"code":"move_permission_denied","message":"missing move ACL"}}"""));
        });

        using var store = CreateConnectedStore(handler, joinToken: FakeJwt);
        var toasts = CaptureToasts(store);

        ParticipantMoveResult result = await store.MoveParticipantAsync("lobby", "ops", "maya");

        Assert.False(result.Succeeded);
        Assert.False(result.UsedAdminFallback);
        Assert.Equal("move_permission_denied", result.ErrorCode);
        Assert.DoesNotContain(paths, p => p.StartsWith("/api/v1/admin/", StringComparison.Ordinal));
        Assert.Contains(toasts, t => t.Severity == ToastSeverity.Error);
    }

    [Fact]
    public async Task MoveParticipantAsync_SameChannel_RejectsWithoutHttpCall()
    {
        int calls = 0;
        using var handler = new StubHttpMessageHandler((_, _) =>
        {
            calls++;
            return Task.FromResult(JsonResponse(HttpStatusCode.OK, "{}"));
        });

        using var store = CreateConnectedStore(handler, joinToken: FakeJwt);
        ParticipantMoveResult result = await store.MoveParticipantAsync("lobby", "lobby", "maya");

        Assert.False(result.Succeeded);
        Assert.Equal("same_channel", result.ErrorCode);
        Assert.Equal(0, calls);
    }

    [Fact]
    public async Task MoveParticipantAsync_StaleScopeDuringMoveOrRefresh_DiscardsSilently()
    {
        var moveEntered = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseMove = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        using var handler = new StubHttpMessageHandler(async (req, _) =>
        {
            if (req.RequestUri!.AbsolutePath == "/api/v1/channels/lobby/participants/maya/move")
            {
                moveEntered.SetResult();
                await releaseMove.Task;
                return JsonResponse(
                    HttpStatusCode.OK,
                    """{"room_name":"mumbo-lobby","identity":"maya","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"sfu_move"}""");
            }

            return JsonResponse(HttpStatusCode.OK, ChannelsJson);
        });

        using var store = CreateConnectedStore(handler, joinToken: FakeJwt);
        var toasts = CaptureToasts(store);

        Task<ParticipantMoveResult> moveTask = store.MoveParticipantAsync("lobby", "ops", "maya");
        await moveEntered.Task;

        // Mutate session scope (rotate token / bump generation) while HTTP move is in-flight
        SetPrivateField(store, "_sessionScopeGeneration", 99UL);
        releaseMove.SetResult();

        ParticipantMoveResult result = await moveTask;
        Assert.False(result.Succeeded);
        Assert.Equal("stale_scope", result.ErrorCode);
        Assert.Empty(toasts);
    }

    [Fact]
    public async Task MoveParticipantAsync_StaleTokenAfterRefresh_DiscardsSilently()
    {
        bool rotated = false;
        using var handler = new StubHttpMessageHandler((req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/channels/lobby/participants/maya/move")
            {
                return Task.FromResult(JsonResponse(
                    HttpStatusCode.OK,
                    """{"room_name":"mumbo-lobby","identity":"maya","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"sfu_move"}"""));
            }

            if (path == "/api/v1/channels")
            {
                rotated = true;
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, ChannelsJson));
            }

            return Task.FromResult(JsonResponse(HttpStatusCode.OK, """{"participants":[]}"""));
        });

        using var store = CreateConnectedStore(handler, joinToken: FakeJwt);
        var toasts = CaptureToasts(store);

        using var rotatingHandler = new StubHttpMessageHandler((req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/channels/lobby/participants/maya/move")
            {
                return Task.FromResult(JsonResponse(
                    HttpStatusCode.OK,
                    """{"room_name":"mumbo-lobby","identity":"maya","action":"move","ok":true,"target_channel_id":"ops","destination_room":"mumbo-ops","move_mode":"sfu_move"}"""));
            }

            if (path == "/api/v1/channels")
            {
                SetPrivateField(store, "_activeJoinToken", "different-rotated-jwt");
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, ChannelsJson));
            }

            return Task.FromResult(JsonResponse(HttpStatusCode.OK, """{"participants":[]}"""));
        });

        SetPrivateField(store, "_apiClient", new MumboApiClient("https://voice.example.test", new HttpClient(rotatingHandler)));
        ParticipantMoveResult result = await store.MoveParticipantAsync("lobby", "ops", "maya");
        Assert.False(rotated);
        Assert.False(result.Succeeded);
        Assert.Equal("stale_scope", result.ErrorCode);
        Assert.Empty(toasts);
    }

    private const string ChannelsJson = """
        {
          "channels": [
            {"id":"lobby","parent_id":null,"name":"Lobby","description":"","position":0,"max_users":0,"room_name":"mumbo-lobby","created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":true}},
            {"id":"ops","parent_id":"lobby","name":"Ops","description":"","position":1,"max_users":0,"room_name":"mumbo-ops","created_at":"2026-12-25T00:00:00Z","my_permissions":{"traverse":true,"enter":true,"speak":true,"text_message":true,"screen_share":false,"screen_share_audio":false,"camera":false,"write_acl":false,"move":true}}
          ]
        }
        """;

    private static MumboSessionStore CreateConnectedStore(HttpMessageHandler handler, string? joinToken)
    {
        var store = new MumboSessionStore(new NoOpVoiceTransport());
        var apiClient = new MumboApiClient("https://voice.example.test", new HttpClient(handler));
        SetPrivateField(store, "_apiClient", apiClient);
        SetPrivateField(store, "_activeJoinToken", joinToken);
        SetPrivateField(store, "_activeJoinTokenChannelId", joinToken is null ? null : "lobby");
        SetPrivateField(store, "_activeBookmark", new ServerBookmark("b1", "Demo", "https://voice.example.test", "self", "Self"));
        SetPrivateField(store, "_channels", new List<Channel>
        {
            new("lobby", null, "Lobby", "", 0, 0, "mumbo-lobby", "2026-12-25T00:00:00Z", MyPermissions: new EffectivePermissions(Move: true)),
            new("ops", "lobby", "Ops", "", 1, 0, "mumbo-ops", "2026-12-25T00:00:00Z", MyPermissions: new EffectivePermissions(Move: true)),
        });
        return store;
    }

    private static List<ToastMessage> CaptureToasts(MumboSessionStore store)
    {
        var toasts = new List<ToastMessage>();
        store.PropertyChanged += (_, args) =>
        {
            if (args.PropertyName == nameof(MumboSessionStore.LatestToast) && store.LatestToast is { } toast)
            {
                toasts.Add(toast);
            }
        };
        return toasts;
    }

    private static void SetPrivateField(object target, string fieldName, object? value)
    {
        FieldInfo? field = target.GetType().GetField(fieldName, BindingFlags.Instance | BindingFlags.NonPublic);
        Assert.NotNull(field);
        field!.SetValue(target, value);
    }

    private static HttpResponseMessage JsonResponse(HttpStatusCode status, string json) =>
        new(status)
        {
            Content = new StringContent(json, Encoding.UTF8, "application/json"),
        };

    private sealed class StubHttpMessageHandler(
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> responder) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            responder(request, cancellationToken);
    }

    private sealed class NoOpVoiceTransport : IVoiceTransport
    {
        public VoiceConnectionState ConnectionState => VoiceConnectionState.Disconnected;
        public string? ActiveChannelId => null;
        public string? ActiveRoomName => null;
        public bool IsMuted => false;
        public bool IsDeafened => false;
        public bool IsTransmitting => false;
        public IReadOnlyList<ParticipantState> Participants => [];
        public event EventHandler? StateChanged { add { } remove { } }
        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task DisconnectAsync(CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetMutedAsync(bool muted, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetDeafenedAsync(bool deafened, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public Task SetTransmittingAsync(bool transmitting, CancellationToken cancellationToken = default) => Task.CompletedTask;
        public ValueTask DisposeAsync() => ValueTask.CompletedTask;
    }
}
