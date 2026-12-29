using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class AccountAuthAndCapabilitiesTests
{
    private const string ServerAUrl = "https://alpha.mumbo.test";
    private const string ServerBUrl = "https://beta.mumbo.test";
    private const string FakePassword = "Sup3rSecretPassword!926";
    private const string FakePassphrase = "InstancePassphrase!926";
    private const string FakeInvite = "inv_secret_926_code";
    private const string FakeAccessToken = "mbs_access_token_secret_926";
    private const string FakeRefreshToken = "mbr_refresh_token_secret_926";
    private const string FakeRotatedAccessToken = "mbs_access_token_rotated_926";
    private const string FakeRotatedRefreshToken = "mbr_refresh_token_rotated_926";
    private const string FakeGuestJoinJwt = "eyJhbGciOiJIUzI1NiJ9.guest-join.sig";
    private const string FakeAccountJoinJwt = "eyJhbGciOiJIUzI1NiJ9.account-join.sig";
    private const string FakeOperatorToken = "adm_operator_secret_926";

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    private static AuthUser MakeUser(
        string userId = "usr_alice",
        string displayName = "Alice Account",
        string provider = "local",
        string? username = "alice") =>
        new(
            UserId: userId,
            DisplayName: displayName,
            Provider: provider,
            CreatedAt: "2026-12-29T00:00:00Z",
            UpdatedAt: "2026-12-29T00:00:00Z",
            LastSeenAt: "2026-12-29T00:00:00Z",
            Username: username);

    private static AuthSessionResponse MakeSessionResponse(
        string userId = "usr_alice",
        string displayName = "Alice Account",
        string accessToken = FakeAccessToken,
        string refreshToken = FakeRefreshToken,
        string authMethod = "local_login") =>
        new(
            User: MakeUser(userId, displayName, provider: authMethod == "guest" ? "guest" : "local"),
            AccessToken: accessToken,
            AccessExpiresAt: "2026-12-29T01:00:00Z",
            RefreshToken: refreshToken,
            RefreshExpiresAt: "2027-01-29T00:00:00Z",
            FamilyId: "fam_123",
            AuthMethod: authMethod);

    private static ServerInfo MakeServerInfo(
        string name = "Alpha",
        string? authMode = "optional",
        bool? allowLocalAccounts = true,
        bool? guestDirectMessages = true,
        bool? adminApiAvailable = true) =>
        new(
            Name: name,
            Version: "1.0.0",
            ProtocolVersion: "1",
            LiveKitUrl: "wss://lk.mumbo.test",
            RootChannelId: "root",
            ChannelCount: 1,
            AuthMode: authMode,
            AllowLocalAccounts: allowLocalAccounts,
            GuestDirectMessages: guestDirectMessages,
            AdminApiAvailable: adminApiAvailable);

    private static Channel MakeChannel(string id = "root", string name = "General", string roomName = "mumbo-root") =>
        new(
            Id: id,
            ParentId: null,
            Name: name,
            Description: "",
            Position: 0,
            MaxUsers: 0,
            RoomName: roomName,
            CreatedAt: "2026-12-29T00:00:00Z");

    private static HttpResponseMessage JsonResp<T>(HttpStatusCode status, T payload) =>
        new(status)
        {
            Content = new StringContent(JsonSerializer.Serialize(payload), Encoding.UTF8, "application/json"),
        };

    private static HttpResponseMessage ErrorResp(HttpStatusCode status, string code, string message) =>
        new(status)
        {
            Content = new StringContent(
                JsonSerializer.Serialize(new ApiErrorEnvelope(new ApiErrorDetail(code, message))),
                Encoding.UTF8,
                "application/json"),
        };

    private sealed class StubVoiceTransport : IVoiceTransport
    {
        public event EventHandler? StateChanged;

        public VoiceConnectionState ConnectionState { get; private set; } = VoiceConnectionState.Disconnected;
        public string? ActiveChannelId { get; private set; }
        public string? ActiveRoomName { get; private set; }
        public bool IsMuted { get; private set; }
        public bool IsDeafened { get; private set; }
        public bool IsTransmitting { get; private set; }
        public IReadOnlyList<ParticipantState> Participants { get; private set; } = [];
        public string? LastConnectedToken { get; private set; }
        public string? LastConnectedIdentity { get; private set; }
        public List<string> LifecycleLog { get; } = [];

        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
        {
            LastConnectedToken = token.Token;
            LastConnectedIdentity = token.Identity;
            ActiveChannelId = token.ChannelId;
            ActiveRoomName = token.RoomName;
            ConnectionState = VoiceConnectionState.Connected;
            Participants =
            [
                new ParticipantState(token.Identity, token.DisplayName, false, IsMuted, IsDeafened, IsLocal: true),
            ];
            LifecycleLog.Add($"connect:{token.Identity}");
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.CompletedTask;
        }

        public Task<ulong> BeginChannelSwitchAsync(
            string targetChannelId,
            string targetRoomName,
            string? targetServerUrl,
            CancellationToken cancellationToken = default) => Task.FromResult(1UL);

        public Task<bool> ConnectChannelSwitchAsync(
            ulong generation,
            JoinTokenResponse token,
            CancellationToken cancellationToken = default)
        {
            LastConnectedToken = token.Token;
            LastConnectedIdentity = token.Identity;
            ActiveChannelId = token.ChannelId;
            ActiveRoomName = token.RoomName;
            ConnectionState = VoiceConnectionState.Connected;
            LifecycleLog.Add($"warm-switch:{token.Identity}");
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.FromResult(true);
        }

        public Task DisconnectAsync(CancellationToken cancellationToken = default)
        {
            ConnectionState = VoiceConnectionState.Disconnected;
            ActiveChannelId = null;
            ActiveRoomName = null;
            Participants = [];
            LifecycleLog.Add("disconnect");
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

        public void Dispose()
        {
        }
    }

    private sealed class RecordingHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }

    private static MumboApiClient MakeClient(
        string baseUrl,
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler) =>
        new(baseUrl, new HttpClient(new RecordingHandler(handler)));

    // -----------------------------------------------------------------------
    // 1. ServerInfo Tri-State Capability Parsing
    // -----------------------------------------------------------------------

    [Fact]
    public void ServerInfo_DecodesExplicitCapabilitiesAndPreservesNullWhenOmitted()
    {
        string explicitJson = """
        {
          "name": "Hardened",
          "version": "1.2.3",
          "protocol_version": "1",
          "livekit_url": "wss://lk.example.test",
          "root_channel_id": "root",
          "channel_count": 3,
          "auth_mode": "Invite_Only",
          "allow_local_accounts": false,
          "guest_direct_messages": false,
          "admin_api_available": false
        }
        """;
        ServerInfo? explicitInfo = JsonSerializer.Deserialize<ServerInfo>(explicitJson, JsonOptions);
        Assert.NotNull(explicitInfo);
        Assert.Equal("invite_only", explicitInfo!.NormalizedAuthMode);
        Assert.True(explicitInfo.RequiresInviteForAccountRegistration);
        Assert.False(explicitInfo.RequiresPassphraseForAccountRegistration);
        Assert.True(explicitInfo.AreLocalAccountsExplicitlyDisabled);
        Assert.True(explicitInfo.AreGuestDirectMessagesExplicitlyDisabled);
        Assert.True(explicitInfo.IsAdminApiExplicitlyUnavailable);

        string legacyJson = """
        {
          "name": "Legacy",
          "version": "0.9.0",
          "protocol_version": "1",
          "livekit_url": "wss://lk.example.test",
          "root_channel_id": "root",
          "channel_count": 1
        }
        """;
        ServerInfo? legacyInfo = JsonSerializer.Deserialize<ServerInfo>(legacyJson, JsonOptions);
        Assert.NotNull(legacyInfo);
        Assert.Null(legacyInfo!.AuthMode);
        Assert.Null(legacyInfo.AllowLocalAccounts);
        Assert.Null(legacyInfo.GuestDirectMessages);
        Assert.Null(legacyInfo.AdminApiAvailable);
        Assert.False(legacyInfo.AreLocalAccountsExplicitlyDisabled);
        Assert.False(legacyInfo.AreGuestDirectMessagesExplicitlyDisabled);
        Assert.False(legacyInfo.IsAdminApiExplicitlyUnavailable);
    }

    // -----------------------------------------------------------------------
    // 2. Account Auth Modes, Validation, Error Mapping & Secret Redaction
    // -----------------------------------------------------------------------

    [Fact]
    public void AccountAuthDialogLogic_RespectsServerCapabilitiesAndValidation()
    {
        ServerInfo openServer = MakeServerInfo(authMode: "optional", allowLocalAccounts: true);
        Assert.Equal(
            [AccountAuthMode.LocalLogin, AccountAuthMode.LocalRegister, AccountAuthMode.Invite, AccountAuthMode.Passphrase],
            AccountAuthDialogLogic.AvailableModes(openServer));
        Assert.Equal(AccountAuthMode.LocalLogin, AccountAuthDialogLogic.DefaultMode(openServer));

        ServerInfo inviteNoLocal = MakeServerInfo(authMode: "invite_only", allowLocalAccounts: false);
        Assert.Equal([AccountAuthMode.Invite, AccountAuthMode.Passphrase], AccountAuthDialogLogic.AvailableModes(inviteNoLocal));
        Assert.Equal(AccountAuthMode.Invite, AccountAuthDialogLogic.DefaultMode(inviteNoLocal));
        Assert.False(AccountAuthDialogLogic.CanSubmit(AccountAuthMode.LocalLogin, inviteNoLocal, "alice", FakePassword, "", ""));

        ServerInfo passphraseRegister = MakeServerInfo(authMode: "passphrase", allowLocalAccounts: true);
        Assert.Equal(AccountAuthMode.Passphrase, AccountAuthDialogLogic.DefaultMode(passphraseRegister));
        Assert.True(AccountAuthDialogLogic.RequiresPassphraseOnRegister(passphraseRegister));
        Assert.False(AccountAuthDialogLogic.CanSubmit(AccountAuthMode.LocalRegister, passphraseRegister, "alice", FakePassword, "", ""));
        Assert.True(AccountAuthDialogLogic.CanSubmit(AccountAuthMode.LocalRegister, passphraseRegister, "alice", FakePassword, "", FakePassphrase));

        Assert.NotNull(AccountAuthValidation.ValidateUsername("ab"));
        Assert.NotNull(AccountAuthValidation.ValidateUsername("alice!bad"));
        Assert.Null(AccountAuthValidation.ValidateUsername(" Alice_01.-test "));
        Assert.NotNull(AccountAuthValidation.ValidateRegistrationPassword("short7"));
        Assert.Null(AccountAuthValidation.ValidateRegistrationPassword("longenough8"));
    }

    [Theory]
    [InlineData(HttpStatusCode.Unauthorized, "invalid_credentials", "Invalid username or password.")]
    [InlineData(HttpStatusCode.Conflict, "username_taken", "That username is already taken.")]
    [InlineData(HttpStatusCode.Forbidden, "invalid_invite", "The invite code is invalid.")]
    [InlineData(HttpStatusCode.Forbidden, "local_accounts_disabled", "Local accounts are disabled on this server.")]
    [InlineData(HttpStatusCode.BadRequest, "invalid_input", "Please check your details and try again.")]
    [InlineData(HttpStatusCode.TooManyRequests, "rate_limited", "Too many attempts. Please wait and try again.")]
    public void AccountAuthErrorMapper_MapsKnownCodesWithoutEchoingSecrets(
        HttpStatusCode status,
        string code,
        string expected)
    {
        var ex = new MumboApiException(status, code, $"Server echoed {FakePassword} {FakeInvite} {FakePassphrase}");
        string mapped = AccountAuthErrorMapper.UserMessage(ex);
        Assert.Equal(expected, mapped);
        Assert.DoesNotContain(FakePassword, mapped, StringComparison.Ordinal);
        Assert.DoesNotContain(FakeInvite, mapped, StringComparison.Ordinal);
        Assert.DoesNotContain(FakePassphrase, mapped, StringComparison.Ordinal);
    }

    [Fact]
    public void AuthDtos_AndMcpSnapshot_RedactAllSecrets()
    {
        var req = new AuthSessionRequest("local_register", "Alice", FakePassphrase, FakeInvite, "alice", FakePassword);
        var resp = MakeSessionResponse();
        var refresh = new AuthRefreshRequest(FakeRefreshToken);
        var logout = new AuthLogoutRequest(FakeRefreshToken);
        StoredAuthSession stored = StoredAuthSession.FromResponse(ServerAUrl, resp);

        foreach (string text in new[] { req.ToString(), resp.ToString(), refresh.ToString(), logout.ToString(), stored.ToString() })
        {
            Assert.DoesNotContain(FakePassword, text, StringComparison.Ordinal);
            Assert.DoesNotContain(FakePassphrase, text, StringComparison.Ordinal);
            Assert.DoesNotContain(FakeInvite, text, StringComparison.Ordinal);
            Assert.DoesNotContain(FakeAccessToken, text, StringComparison.Ordinal);
            Assert.DoesNotContain(FakeRefreshToken, text, StringComparison.Ordinal);
        }

        var vault = new InMemoryAuthCredentialStore();
        using var store = new MumboSessionStore(new StubVoiceTransport(), authCredentialStore: vault);
        store.SaveAuthenticatedSession(resp, ServerAUrl);
        string mcpJson = MumboClientMcpBridge.BuildSanitizedSnapshotJson(store, "windows");
        Assert.DoesNotContain(FakeAccessToken, mcpJson, StringComparison.Ordinal);
        Assert.DoesNotContain(FakeRefreshToken, mcpJson, StringComparison.Ordinal);
    }

    // -----------------------------------------------------------------------
    // 3. MumboApiClient Auth Endpoints & Bearer Header Join Token
    // -----------------------------------------------------------------------

    [Fact]
    public async Task MumboApiClient_AuthEndpoints_UseNoStoreAndHeaderBearer()
    {
        var observed = new List<(HttpMethod Method, string Path, string? Auth, bool NoStore)>();
        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            observed.Add((
                req.Method,
                req.RequestUri!.AbsolutePath,
                req.Headers.Authorization?.ToString(),
                req.Headers.CacheControl?.NoStore == true));

            return Task.FromResult(req.RequestUri.AbsolutePath switch
            {
                "/api/v1/auth/session" => JsonResp(HttpStatusCode.Created, MakeSessionResponse()),
                "/api/v1/auth/refresh" => JsonResp(HttpStatusCode.OK, MakeSessionResponse(accessToken: FakeRotatedAccessToken, refreshToken: FakeRotatedRefreshToken)),
                "/api/v1/auth/me" => JsonResp(HttpStatusCode.OK, new AuthMeResponse(MakeUser(), "fam_123", "2026-12-29T01:00:00Z", "local_login")),
                "/api/v1/auth/logout" => new HttpResponseMessage(HttpStatusCode.NoContent),
                "/api/v1/channels/root/token" => JsonResp(HttpStatusCode.OK, new JoinTokenResponse("wss://lk.mumbo.test", FakeAccountJoinJwt, "root", "mumbo-root", "usr_alice", "Alice Account", "2026-12-29T01:00:00Z")),
                _ => ErrorResp(HttpStatusCode.NotFound, "not_found", "missing"),
            });
        });

        AuthSessionResponse created = await client.CreateAuthSessionAsync(new AuthSessionRequest("local_login", Username: "alice", Password: FakePassword));
        Assert.Equal("usr_alice", created.User.UserId);
        AuthSessionResponse refreshed = await client.RefreshAuthSessionAsync(new AuthRefreshRequest(FakeRefreshToken));
        Assert.Equal(FakeRotatedAccessToken, refreshed.AccessToken);
        AuthMeResponse me = await client.GetAuthMeAsync(FakeRotatedAccessToken);
        Assert.Equal("usr_alice", me.User.UserId);
        await client.LogoutAuthSessionAsync(FakeRotatedAccessToken, new AuthLogoutRequest(FakeRotatedRefreshToken));
        JoinTokenResponse join = await client.RequestJoinTokenAsync("root", new JoinTokenRequest("guest-id", "Guest"), bearerToken: FakeAccessToken);
        Assert.Equal("usr_alice", join.Identity);

        Assert.All(observed, entry => Assert.True(entry.NoStore));
        Assert.Equal($"Bearer {FakeRotatedAccessToken}", observed[2].Auth);
        Assert.Equal($"Bearer {FakeRotatedAccessToken}", observed[3].Auth);
        Assert.Equal($"Bearer {FakeAccessToken}", observed[4].Auth);
    }

    // -----------------------------------------------------------------------
    // 4. Vault Lock Preservation (Never Downgrade to Guest)
    // -----------------------------------------------------------------------

    [Fact]
    public async Task ConnectAndRestore_WhenVaultLocked_DoesNotDowngradeToGuest()
    {
        var vault = new InMemoryAuthCredentialStore();
        var transport = new StubVoiceTransport();
        var channels = new ChannelsResponse([MakeChannel()]);
        bool sawJoinToken = false;

        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, channels));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            if (path == "/api/v1/channels/root/token")
            {
                sawJoinToken = true;
                return Task.FromResult(ErrorResp(HttpStatusCode.Unauthorized, "unauthorized", "should not run"));
            }
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", "missing"));
        });

        using var store = new MumboSessionStore(
            transport,
            clientFactory: _ => client,
            authCredentialStore: vault);

        var bookmark = new ServerBookmark("b1", "Alpha", ServerAUrl, "guest-alice", "Guest Alice");
        await store.ConnectAsync(bookmark);
        store.SaveAuthenticatedSession(MakeSessionResponse("usr_alice", "Alice Account"), ServerAUrl);
        Assert.True(store.IsSignedInToServerAccount);
        Assert.Equal("usr_alice", store.EffectiveLocalIdentity);

        vault.IsLocked = true;
        IdentityResolutionOutcome outcome = store.RestoreSessionForReconnect(ServerAUrl);
        Assert.Equal(IdentityResolutionKind.DeferredVaultLocked, outcome.Kind);
        Assert.True(store.IsCredentialStoreLocked);
        Assert.True(store.IsSignedInToServerAccount);
        Assert.Equal("usr_alice", store.EffectiveLocalIdentity);

        await store.JoinChannelAsync("root");
        Assert.False(sawJoinToken);
    }

    // -----------------------------------------------------------------------
    // 5. Post-Sign-In Re-Mint, DM Reload & Failed Re-Mint Clears Guest Token
    // -----------------------------------------------------------------------

    [Fact]
    public async Task AuthenticateSession_WhileInChannel_RemintsWithBearerReconnectsVoiceAndReloadsDms()
    {
        var vault = new InMemoryAuthCredentialStore();
        var transport = new StubVoiceTransport();
        var channels = new ChannelsResponse([MakeChannel()]);
        var tokenAuthHeaders = new List<string?>();
        var sseAuthHeaders = new List<string?>();
        var accountSseConnected = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int dmInboxCalls = 0;
        var dmInboxHeaders = new List<string?>();
        int tokenSeq = 0;

        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            string? auth = req.Headers.Authorization?.ToString();
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo(guestDirectMessages: false)));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, channels));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events")
            {
                lock (sseAuthHeaders)
                {
                    sseAuthHeaders.Add(auth);
                }

                if (auth == $"Bearer {FakeAccountJoinJwt}")
                {
                    accountSseConnected.TrySetResult();
                }

                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            }
            if (path == "/api/v1/channels/root/token")
            {
                lock (tokenAuthHeaders)
                {
                    tokenAuthHeaders.Add(auth);
                }

                int idx = Interlocked.Increment(ref tokenSeq);
                bool hasBearer = auth == $"Bearer {FakeAccessToken}";
                string id = hasBearer ? "usr_alice" : "guest-alice";
                string tok = hasBearer ? FakeAccountJoinJwt : $"{FakeGuestJoinJwt}-{idx}";
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse("wss://lk.mumbo.test", tok, "root", "mumbo-root", id, hasBearer ? "Alice Account" : "Guest Alice", "2026-12-29T01:00:00Z")));
            }
            if (path == "/api/v1/auth/session")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.Created, MakeSessionResponse("usr_alice", "Alice Account")));
            }
            if (path == "/api/v1/direct-messages")
            {
                Interlocked.Increment(ref dmInboxCalls);
                lock (dmInboxHeaders)
                {
                    dmInboxHeaders.Add(auth);
                }

                return Task.FromResult(JsonResp(HttpStatusCode.OK, new DirectConversationListResponse([])));
            }
            if (path.EndsWith("/messages", StringComparison.Ordinal))
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse([], HasMore: false)));
            }
            if (path.EndsWith("/read-cursors", StringComparison.Ordinal))
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelReadCursorsResponse("root", [], 0)));
            }
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", path));
        });

        using var store = new MumboSessionStore(
            transport,
            clientFactory: _ => client,
            authCredentialStore: vault);

        var bookmark = new ServerBookmark("b1", "Alpha", ServerAUrl, "guest-alice", "Guest Alice");
        await store.ConnectAsync(bookmark);
        await store.JoinChannelAsync("root");
        Assert.Equal("guest-alice", store.EffectiveLocalIdentity);
        Assert.Null(tokenAuthHeaders[0]);

        ResolvedIdentitySummary summary = await store.AuthenticateSessionAsync(
            new AuthSessionRequest("local_login", Username: "alice", Password: FakePassword));

        await accountSseConnected.Task.WaitAsync(TimeSpan.FromSeconds(2));
        Assert.Equal("usr_alice", summary.UserId);
        Assert.Equal("usr_alice", store.EffectiveLocalIdentity);
        Assert.Equal("usr_alice", store.ActiveJoinTokenIdentity);
        Assert.Equal($"Bearer {FakeAccessToken}", tokenAuthHeaders[1]);
        Assert.Equal("usr_alice", transport.LastConnectedIdentity);
        Assert.Equal(FakeAccountJoinJwt, transport.LastConnectedToken);
        Assert.True(dmInboxCalls >= 1);
        lock (dmInboxHeaders)
        {
            Assert.Equal($"Bearer {FakeAccountJoinJwt}", dmInboxHeaders.Last());
        }

        lock (sseAuthHeaders)
        {
            Assert.Contains($"Bearer {FakeAccountJoinJwt}", sseAuthHeaders);
        }
    }

    [Fact]
    public async Task AuthenticateSession_WhenRemintFails_ClearsStaleGuestTokenAndSkipsDmReload()
    {
        var vault = new InMemoryAuthCredentialStore();
        var transport = new StubVoiceTransport();
        var channels = new ChannelsResponse([MakeChannel()]);
        int tokenCalls = 0;
        int dmCalls = 0;
        var sseAuthHeaders = new List<string?>();
        var unauthSseAfterFailure = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int failedMintObserved = 0;

        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            string? auth = req.Headers.Authorization?.ToString();
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, channels));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events")
            {
                lock (sseAuthHeaders)
                {
                    sseAuthHeaders.Add(auth);
                }

                if (Volatile.Read(ref failedMintObserved) == 1 && auth is null)
                {
                    unauthSseAfterFailure.TrySetResult();
                }

                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            }
            if (path == "/api/v1/channels/root/token")
            {
                int call = Interlocked.Increment(ref tokenCalls);
                if (call == 1)
                {
                    return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse("wss://lk.mumbo.test", FakeGuestJoinJwt, "root", "mumbo-root", "guest-alice", "Guest Alice", "2026-12-29T01:00:00Z")));
                }

                Volatile.Write(ref failedMintObserved, 1);
                return Task.FromResult(ErrorResp(HttpStatusCode.InternalServerError, "mint_failed", "boom"));
            }
            if (path == "/api/v1/auth/session")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.Created, MakeSessionResponse("usr_alice", "Alice Account")));
            }
            if (path == "/api/v1/direct-messages")
            {
                Interlocked.Increment(ref dmCalls);
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new DirectConversationListResponse([])));
            }
            if (path.EndsWith("/messages", StringComparison.Ordinal))
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse([], HasMore: false)));
            }
            if (path.EndsWith("/read-cursors", StringComparison.Ordinal))
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelReadCursorsResponse("root", [], 0)));
            }
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", path));
        });

        using var store = new MumboSessionStore(
            transport,
            clientFactory: _ => client,
            authCredentialStore: vault);

        await store.ConnectAsync(new ServerBookmark("b1", "Alpha", ServerAUrl, "guest-alice", "Guest Alice"));
        await store.JoinChannelAsync("root");

        await store.AuthenticateSessionAsync(
            new AuthSessionRequest("local_login", Username: "alice", Password: FakePassword));

        await unauthSseAfterFailure.Task.WaitAsync(TimeSpan.FromSeconds(2));
        Assert.False(store.HasActiveJoinToken);
        Assert.Null(store.ActiveJoinTokenIdentity);
        Assert.Equal("usr_alice", store.EffectiveLocalIdentity);
        Assert.Equal(VoiceConnectionState.Disconnected, transport.ConnectionState);
        Assert.Equal(0, dmCalls);
        Assert.Equal(AccountAuthCopy.SignedInRejoinToast, store.LatestToast?.Message);
        lock (sseAuthHeaders)
        {
            Assert.Null(sseAuthHeaders.Last());
        }
    }

    // -----------------------------------------------------------------------
    // 6. Logout (Disconnect vs Keep Connected as Guest)
    // -----------------------------------------------------------------------

    [Fact]
    public async Task Logout_KeepConnectedAsGuest_DisconnectsVoiceBeforeRemintingGuest()
    {
        var vault = new InMemoryAuthCredentialStore();
        var transport = new StubVoiceTransport();
        var channels = new ChannelsResponse([MakeChannel()]);
        int logoutCalls = 0;

        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            string? auth = req.Headers.Authorization?.ToString();
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo(authMode: "optional")));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, channels));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            if (path == "/api/v1/channels/root/token")
            {
                bool hasBearer = auth == $"Bearer {FakeAccessToken}";
                string id = hasBearer ? "usr_alice" : "guest-alice";
                string tok = hasBearer ? FakeAccountJoinJwt : FakeGuestJoinJwt;
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse("wss://lk.mumbo.test", tok, "root", "mumbo-root", id, id, "2026-12-29T01:00:00Z")));
            }
            if (path == "/api/v1/auth/logout")
            {
                Interlocked.Increment(ref logoutCalls);
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NoContent));
            }
            if (path.EndsWith("/messages", StringComparison.Ordinal))
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse([], HasMore: false)));
            }
            if (path.EndsWith("/read-cursors", StringComparison.Ordinal))
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelReadCursorsResponse("root", [], 0)));
            }
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", path));
        });

        using var store = new MumboSessionStore(
            transport,
            clientFactory: _ => client,
            authCredentialStore: vault);

        await store.ConnectAsync(new ServerBookmark("b1", "Alpha", ServerAUrl, "guest-alice", "Guest Alice"));
        store.SaveAuthenticatedSession(MakeSessionResponse("usr_alice", "Alice Account"), ServerAUrl);
        await store.JoinChannelAsync("root");
        transport.LifecycleLog.Clear();

        await store.LogoutAndClearCredentialsAsync(keepConnectedAsGuest: true);

        Assert.Equal(1, logoutCalls);
        Assert.False(store.IsSignedInToServerAccount);
        Assert.Equal("guest-alice", store.EffectiveLocalIdentity);
        Assert.Equal(["disconnect", "connect:guest-alice"], transport.LifecycleLog);
        Assert.Null(vault.LoadAuthSession(ServerAUrl));
    }

    // -----------------------------------------------------------------------
    // 7. Generation + Server + Session Race Guards
    // -----------------------------------------------------------------------

    [Fact]
    public async Task RefreshAuthSession_WhenLogoutHappensInFlight_DoesNotResurrectSession()
    {
        var vault = new InMemoryAuthCredentialStore();
        var transport = new StubVoiceTransport();
        var channels = new ChannelsResponse([MakeChannel()]);
        var refreshStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseRefresh = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        MumboApiClient client = MakeClient(ServerAUrl, async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, MakeServerInfo());
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, channels);
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") };
            if (path == "/api/v1/auth/refresh")
            {
                refreshStarted.TrySetResult();
                await releaseRefresh.Task;
                return JsonResp(HttpStatusCode.OK, MakeSessionResponse(accessToken: FakeRotatedAccessToken, refreshToken: FakeRotatedRefreshToken));
            }
            if (path == "/api/v1/auth/logout")
            {
                return new HttpResponseMessage(HttpStatusCode.NoContent);
            }
            return ErrorResp(HttpStatusCode.NotFound, "not_found", path);
        });

        using var store = new MumboSessionStore(
            transport,
            clientFactory: _ => client,
            authCredentialStore: vault);

        await store.ConnectAsync(new ServerBookmark("b1", "Alpha", ServerAUrl, "guest-alice", "Guest Alice"));
        store.SaveAuthenticatedSession(MakeSessionResponse("usr_alice", "Alice Account"), ServerAUrl);

        Task<IdentityResolutionOutcome> refreshTask = store.RefreshAuthenticatedSessionForReconnectAsync(ServerAUrl);
        await refreshStarted.Task;
        await store.LogoutAndClearCredentialsAsync();
        releaseRefresh.TrySetResult();

        IdentityResolutionOutcome refreshOutcome = await refreshTask;
        Assert.Equal(IdentityResolutionKind.None, refreshOutcome.Kind);
        Assert.False(store.IsSignedInToServerAccount);
        Assert.Null(vault.LoadAuthSession(ServerAUrl));
    }

    [Fact]
    public async Task CreateAuthSession_WhenServerSwitchesInFlight_DoesNotPolluteNewServer()
    {
        var vault = new InMemoryAuthCredentialStore();
        var transport = new StubVoiceTransport();
        var channels = new ChannelsResponse([MakeChannel()]);
        var authStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseAuth = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        MumboApiClient clientA = MakeClient(ServerAUrl, async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, MakeServerInfo(name: "Alpha"));
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, channels);
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") };
            if (path == "/api/v1/auth/session")
            {
                authStarted.TrySetResult();
                await releaseAuth.Task;
                return JsonResp(HttpStatusCode.Created, MakeSessionResponse("usr_alice", "Alice A"));
            }
            return ErrorResp(HttpStatusCode.NotFound, "not_found", path);
        });

        MumboApiClient clientB = MakeClient(ServerBUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo(name: "Beta")));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, channels));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", path));
        });

        using var store = new MumboSessionStore(
            transport,
            clientFactory: url => url.Contains("beta", StringComparison.OrdinalIgnoreCase) ? clientB : clientA,
            authCredentialStore: vault);

        await store.ConnectAsync(new ServerBookmark("b1", "Alpha", ServerAUrl, "guest-a", "Guest A"));
        Task<ResolvedIdentitySummary> authTask = store.AuthenticateSessionAsync(
            new AuthSessionRequest("local_login", Username: "alice", Password: FakePassword));
        await authStarted.Task;
        await store.ConnectAsync(new ServerBookmark("b2", "Beta", ServerBUrl, "guest-b", "Guest B"));
        releaseAuth.TrySetResult();

        await Assert.ThrowsAsync<OperationCanceledException>(() => authTask);
        Assert.Equal("Beta", store.ServerInfo?.Name);
        Assert.Equal("guest-b", store.EffectiveLocalIdentity);
        Assert.False(store.IsSignedInToServerAccount);
        Assert.Null(vault.LoadAuthSession(ServerAUrl));
        Assert.Null(vault.LoadAuthSession(ServerBUrl));
    }

    // -----------------------------------------------------------------------
    // 8. EffectiveLocalIdentity Across Messaging / Edit / DM / Self Checks
    // -----------------------------------------------------------------------

    [Fact]
    public async Task EffectiveLocalIdentity_UsedConsistentlyForSendChatSendDmAndEdits()
    {
        var vault = new InMemoryAuthCredentialStore();
        var transport = new StubVoiceTransport();
        var channels = new ChannelsResponse([MakeChannel()]);
        CreateMessageRequest? sentChannelMsg = null;
        CreateMessageRequest? sentDm = null;

        MumboApiClient client = MakeClient(ServerAUrl, async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, MakeServerInfo());
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, channels);
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") };
            if (path == "/api/v1/channels/root/token")
            {
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse("wss://lk.mumbo.test", FakeAccountJoinJwt, "root", "mumbo-root", "usr_confirmed", "Alice Account", "2026-12-29T01:00:00Z"));
            }
            if (path == "/api/v1/channels/root/messages" && req.Method == HttpMethod.Post)
            {
                string body = await req.Content!.ReadAsStringAsync();
                sentChannelMsg = JsonSerializer.Deserialize<CreateMessageRequest>(body, JsonOptions);
                return JsonResp(HttpStatusCode.Created, new MessageMutationResponse(
                    new MessageDto("msg_1", 1, sentChannelMsg!.ClientMsgId, "channel", "usr_confirmed", sentChannelMsg.Body, "plain", "2026-12-29T00:00:01Z", ChannelId: "root", SenderDisplayName: "Alice Account"),
                    Deduplicated: false));
            }
            if (path == "/api/v1/direct-messages/peer_bob" && req.Method == HttpMethod.Post)
            {
                string body = await req.Content!.ReadAsStringAsync();
                sentDm = JsonSerializer.Deserialize<CreateMessageRequest>(body, JsonOptions);
                return JsonResp(HttpStatusCode.Created, new MessageMutationResponse(
                    new MessageDto("dm_1", 2, sentDm!.ClientMsgId, "direct", "usr_confirmed", sentDm.Body, "plain", "2026-12-29T00:00:02Z", SenderDisplayName: "Alice Account", RecipientIdentity: "peer_bob"),
                    Deduplicated: false));
            }
            if (path.EndsWith("/messages", StringComparison.Ordinal))
            {
                return JsonResp(HttpStatusCode.OK, new MessageListResponse([], HasMore: false));
            }
            if (path.EndsWith("/read-cursors", StringComparison.Ordinal))
            {
                return JsonResp(HttpStatusCode.OK, new ChannelReadCursorsResponse("root", [], 0));
            }
            return ErrorResp(HttpStatusCode.NotFound, "not_found", path);
        });

        using var store = new MumboSessionStore(
            transport,
            clientFactory: _ => client,
            authCredentialStore: vault);

        await store.ConnectAsync(new ServerBookmark("b1", "Alpha", ServerAUrl, "guest-bookmark-id", "Guest Name"));
        store.SaveAuthenticatedSession(MakeSessionResponse("usr_alice", "Alice Account"), ServerAUrl);
        await store.JoinChannelAsync("root");

        Assert.Equal("usr_confirmed", store.EffectiveLocalIdentity);
        Assert.True(await store.SendChatMessageAsync("root", "hello channel"));
        Assert.Equal("usr_confirmed", sentChannelMsg?.SenderIdentity);
        Assert.True(await store.SendDirectMessageAsync("peer_bob", "hello bob"));
        Assert.Equal("usr_confirmed", sentDm?.SenderIdentity);
    }

    // -----------------------------------------------------------------------
    // 9. DM 403 account_required Privacy-Safe Static Mapping
    // -----------------------------------------------------------------------

    [Fact]
    public async Task SendDirectMessage_On403AccountRequired_EmitsPrivacySafeToastWithSignInAction()
    {
        var vault = new InMemoryAuthCredentialStore();
        var transport = new StubVoiceTransport();
        var channels = new ChannelsResponse([MakeChannel()]);
        const string peerId = "peer_secret_926";
        const string dmBody = "sensitive private dm body 926";

        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo(guestDirectMessages: false)));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, channels));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            if (path == "/api/v1/channels/root/token")
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse("wss://lk.mumbo.test", FakeGuestJoinJwt, "root", "mumbo-root", "guest-alice", "Guest Alice", "2026-12-29T01:00:00Z")));
            }
            if (path == $"/api/v1/direct-messages/{peerId}")
            {
                return Task.FromResult(ErrorResp(HttpStatusCode.Forbidden, "account_required", $"internal error leaking {peerId} and {dmBody}"));
            }
            if (path.EndsWith("/messages", StringComparison.Ordinal))
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new MessageListResponse([], HasMore: false)));
            }
            if (path.EndsWith("/read-cursors", StringComparison.Ordinal))
            {
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelReadCursorsResponse("root", [], 0)));
            }
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", path));
        });

        using var store = new MumboSessionStore(
            transport,
            clientFactory: _ => client,
            authCredentialStore: vault);

        await store.ConnectAsync(new ServerBookmark("b1", "Alpha", ServerAUrl, "guest-alice", "Guest Alice"));
        await store.JoinChannelAsync("root");

        bool sent = await store.SendDirectMessageAsync(peerId, dmBody);
        Assert.False(sent);
        Assert.True(store.DirectMessageRequiresAccount);
        Assert.True(store.IsDirectMessageGuestRestricted);
        Assert.Equal("Sign in required", store.LatestToast?.Title);
        Assert.Equal("Direct messages require a signed-in account.", store.LatestToast?.Message);
        Assert.Equal(ToastAction.OpenAccountAuth, store.LatestToast?.Action);
        Assert.Equal("Sign In", store.LatestToast?.ActionLabel);
        Assert.DoesNotContain(peerId, store.LatestToast?.Message ?? "", StringComparison.Ordinal);
        Assert.DoesNotContain(dmBody, store.LatestToast?.Message ?? "", StringComparison.Ordinal);
    }

    // -----------------------------------------------------------------------
    // 10. Operator Token Capability Gating & HTTP 404 Short-Circuit
    // -----------------------------------------------------------------------

    [Fact]
    public async Task OperatorAuthPolicy_UnavailableSkipsNetwork_And404ShortCircuitsWithoutAuthMeFallback()
    {
        var requestedPaths = new List<string>();
        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            requestedPaths.Add(req.RequestUri!.AbsolutePath);
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", "disabled"));
        });

        ServerInfo unavailable = MakeServerInfo(adminApiAvailable: false);
        Assert.Equal("Operator Sign In (Unavailable)…", OperatorAuthPolicy.MenuLabel(unavailable));
        OperatorAuthResult unavailableResult = await OperatorAuthPolicy.AuthenticateOperatorAsync(
            client, FakeOperatorToken, unavailable);
        Assert.False(unavailableResult.Succeeded);
        Assert.True(unavailableResult.ShortCircuitedUnavailable);
        Assert.Empty(requestedPaths);
        Assert.Contains("MUMBO_ADMIN_ENABLED=true", unavailableResult.ErrorMessage, StringComparison.Ordinal);
        Assert.Contains("MUMBO_ADMIN_LISTEN_ADDR=\"\"", unavailableResult.ErrorMessage, StringComparison.Ordinal);

        ServerInfo legacyNull = MakeServerInfo(adminApiAvailable: null);
        Assert.Equal("Moderation Console…", OperatorAuthPolicy.MenuLabel(legacyNull));
        OperatorAuthResult notFoundResult = await OperatorAuthPolicy.AuthenticateOperatorAsync(
            client, FakeOperatorToken, legacyNull);
        Assert.False(notFoundResult.Succeeded);
        Assert.True(notFoundResult.ShortCircuitedNotFound);
        Assert.Equal(["/api/v1/admin/auth/login"], requestedPaths);
        Assert.DoesNotContain("/api/v1/admin/auth/me", requestedPaths);
        Assert.Contains("MUMBO_ADMIN_ENABLED=true", notFoundResult.ErrorMessage, StringComparison.Ordinal);
        Assert.Contains("MUMBO_ADMIN_LISTEN_ADDR=\"\"", notFoundResult.ErrorMessage, StringComparison.Ordinal);
        Assert.DoesNotContain(FakeOperatorToken, notFoundResult.ErrorMessage ?? "", StringComparison.Ordinal);
    }

    [Fact]
    public async Task ValidateAuthMe_WhenLogoutHappensInFlight_DoesNotResurrectOrRefresh()
    {
        var vault = new InMemoryAuthCredentialStore();
        var transport = new StubVoiceTransport();
        var channels = new ChannelsResponse([MakeChannel()]);
        var meStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseMe = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        int refreshCalls = 0;

        MumboApiClient client = MakeClient(ServerAUrl, async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, MakeServerInfo());
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, channels);
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") };
            if (path == "/api/v1/auth/me")
            {
                meStarted.TrySetResult();
                await releaseMe.Task;
                return ErrorResp(HttpStatusCode.Unauthorized, "unauthorized", "expired");
            }
            if (path == "/api/v1/auth/refresh")
            {
                Interlocked.Increment(ref refreshCalls);
                return JsonResp(HttpStatusCode.OK, MakeSessionResponse(accessToken: FakeRotatedAccessToken, refreshToken: FakeRotatedRefreshToken));
            }
            if (path == "/api/v1/auth/logout")
            {
                return new HttpResponseMessage(HttpStatusCode.NoContent);
            }
            return ErrorResp(HttpStatusCode.NotFound, "not_found", path);
        });

        using var store = new MumboSessionStore(
            transport,
            clientFactory: _ => client,
            authCredentialStore: vault);

        await store.ConnectAsync(new ServerBookmark("b1", "Alpha", ServerAUrl, "guest-alice", "Guest Alice"));
        store.SaveAuthenticatedSession(MakeSessionResponse("usr_alice", "Alice Account"), ServerAUrl);

        Task<IdentityResolutionOutcome> validateTask = store.ValidateAuthenticatedSessionAsync(ServerAUrl);
        await meStarted.Task;
        await store.LogoutAndClearCredentialsAsync();
        releaseMe.TrySetResult();

        IdentityResolutionOutcome outcome = await validateTask;
        Assert.Equal(IdentityResolutionKind.None, outcome.Kind);
        Assert.Equal(0, refreshCalls);
        Assert.False(store.IsSignedInToServerAccount);
        Assert.Null(vault.LoadAuthSession(ServerAUrl));
    }

    [Fact]
    public async Task CreateAuthSessionAsync_OnError_RedactsPasswordPassphraseAndInviteCode()
    {
        MumboApiClient client = MakeClient(ServerAUrl, (_, _) =>
            Task.FromResult(ErrorResp(
                HttpStatusCode.BadRequest,
                "invalid_input",
                $"echoed {FakePassword} {FakePassphrase} {FakeInvite}")));

        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.CreateAuthSessionAsync(new AuthSessionRequest(
                Mode: "local_register",
                Username: "alice",
                Password: FakePassword,
                Passphrase: FakePassphrase,
                InviteCode: FakeInvite)));

        Assert.DoesNotContain(FakePassword, ex.Message, StringComparison.Ordinal);
        Assert.DoesNotContain(FakePassphrase, ex.Message, StringComparison.Ordinal);
        Assert.DoesNotContain(FakeInvite, ex.Message, StringComparison.Ordinal);
    }
}
