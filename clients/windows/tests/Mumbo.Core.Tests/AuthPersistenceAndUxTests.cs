using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class AuthPersistenceAndUxTests
{
    private const string ServerAUrl = "https://alpha.mumbo.test";
    private const string ServerBUrl = "https://beta.mumbo.test";
    private const string FakePassword = "Sup3rSecretPassword!962";
    private const string FakePasswordBob = "BobsSecretPassword!962";
    private const string FakeAccessToken = "mbs_access_token_secret_962";
    private const string FakeRefreshToken = "mbr_refresh_token_secret_962";
    private const string FakeRotatedAccessToken = "mbs_access_token_rotated_962";
    private const string FakeRotatedRefreshToken = "mbr_refresh_token_rotated_962";
    private const string FakeReauthAccessToken = "mbs_access_token_reauth_962";
    private const string FakeReauthRefreshToken = "mbr_refresh_token_reauth_962";
    private const string FakeAccountJoinJwt = "eyJhbGciOiJIUzI1NiJ9.account-join-962.sig";

    private static readonly DateTimeOffset BaseNow = new(2026, 12, 29, 12, 0, 0, TimeSpan.Zero);

    private static AuthUser MakeUser(
        string userId = "usr_alice_962",
        string displayName = "Alice Display",
        string provider = "local",
        string? username = "alice") =>
        new(
            UserId: userId,
            DisplayName: displayName,
            Provider: provider,
            CreatedAt: BaseNow.ToString("O"),
            UpdatedAt: BaseNow.ToString("O"),
            LastSeenAt: BaseNow.ToString("O"),
            Username: username);

    private static AuthSessionResponse MakeSessionResponse(
        string userId = "usr_alice_962",
        string displayName = "Alice Display",
        string? username = "alice",
        string accessToken = FakeAccessToken,
        string refreshToken = FakeRefreshToken,
        string? accessExpiresAt = null,
        string authMethod = "local_login") =>
        new(
            User: MakeUser(userId, displayName, provider: authMethod == "guest" ? "guest" : "local", username: username),
            AccessToken: accessToken,
            AccessExpiresAt: accessExpiresAt ?? BaseNow.AddMinutes(30).ToString("O"),
            RefreshToken: refreshToken,
            RefreshExpiresAt: BaseNow.AddDays(30).ToString("O"),
            FamilyId: "fam_962",
            AuthMethod: authMethod);

    private static ServerInfo MakeServerInfo(string name = "Alpha") =>
        new(
            Name: name,
            Version: "1.0.0",
            ProtocolVersion: "1",
            LiveKitUrl: "wss://lk.mumbo.test",
            RootChannelId: "root",
            ChannelCount: 1,
            AuthMode: "optional",
            AllowLocalAccounts: true,
            GuestDirectMessages: true,
            AdminApiAvailable: true);

    private static Channel MakeChannel(string id = "root", string name = "General", string roomName = "mumbo-root") =>
        new(
            Id: id,
            ParentId: null,
            Name: name,
            Description: "",
            Position: 0,
            MaxUsers: 0,
            RoomName: roomName,
            CreatedAt: BaseNow.ToString("O"));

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

    private static MumboApiClient MakeClient(
        string baseUrl,
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
    {
        var http = new HttpClient(new DelegateHandler(handler))
        {
            BaseAddress = new Uri(baseUrl),
        };
        return new MumboApiClient(baseUrl, http);
    }

    private sealed class DelegateHandler(Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler)
        : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }

    private sealed class InMemoryBookmarkStore : IBookmarkStore
    {
        public List<ServerBookmark> Saved { get; set; } = [];
        public IReadOnlyList<ServerBookmark> Load() => Saved.ToList();
        public void Save(IReadOnlyList<ServerBookmark> bookmarks) => Saved = bookmarks.ToList();
    }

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

        public Task ConnectAsync(JoinTokenResponse token, CancellationToken cancellationToken = default)
        {
            ActiveChannelId = token.ChannelId;
            ActiveRoomName = token.RoomName;
            ConnectionState = VoiceConnectionState.Connected;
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
            ActiveChannelId = token.ChannelId;
            ActiveRoomName = token.RoomName;
            ConnectionState = VoiceConnectionState.Connected;
            StateChanged?.Invoke(this, EventArgs.Empty);
            return Task.FromResult(true);
        }

        public Task CancelChannelSwitchAsync(ulong generation, CancellationToken cancellationToken = default) =>
            Task.CompletedTask;

        public Task DisconnectAsync(CancellationToken cancellationToken = default)
        {
            ActiveChannelId = null;
            ActiveRoomName = null;
            ConnectionState = VoiceConnectionState.Disconnected;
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

        public Task SetParticipantAudioPreferenceAsync(
            string identity,
            double volume,
            bool isLocalMuted,
            CancellationToken cancellationToken = default) => Task.CompletedTask;
    }

    // -----------------------------------------------------------------------
    // 1. Sidebar Footer Visibility Policy (Guest, Signed-In, Vault-Locked)
    // -----------------------------------------------------------------------

    [Fact]
    public void SidebarFooterPolicy_AlwaysShowsLeaveWhenConnected_AndHidesRawUsrIds()
    {
        SidebarFooterActionState disconnected = SidebarFooterPolicy.Resolve(
            isConnected: false,
            isSignedInAccount: false,
            isCredentialStoreLocked: false,
            displayName: "usr_hidden",
            username: null,
            userId: "usr_hidden",
            serverName: "Alpha");
        Assert.False(disconnected.ShowLeaveServerButton);
        Assert.False(disconnected.ShowSignInButton);
        Assert.Equal("Disconnected", disconnected.StatusDisplayLabel);

        SidebarFooterActionState guest = SidebarFooterPolicy.Resolve(
            isConnected: true,
            isSignedInAccount: false,
            isCredentialStoreLocked: false,
            displayName: "Guest Alice",
            username: null,
            userId: "guest-alice",
            serverName: "Alpha");
        Assert.True(guest.ShowLeaveServerButton);
        Assert.True(guest.ShowSignInButton);
        Assert.Equal("Guest Alice · Alpha", guest.StatusDisplayLabel);

        SidebarFooterActionState signedIn = SidebarFooterPolicy.Resolve(
            isConnected: true,
            isSignedInAccount: true,
            isCredentialStoreLocked: false,
            displayName: "usr_123456",
            username: "@alice",
            userId: "usr_123456",
            serverName: "Alpha");
        Assert.True(signedIn.ShowLeaveServerButton);
        Assert.False(signedIn.ShowSignInButton);
        Assert.Equal("alice · Alpha", signedIn.StatusDisplayLabel);
        Assert.DoesNotContain("usr_", signedIn.StatusDisplayLabel, StringComparison.Ordinal);

        SidebarFooterActionState locked = SidebarFooterPolicy.Resolve(
            isConnected: true,
            isSignedInAccount: true,
            isCredentialStoreLocked: true,
            displayName: "usr_123456",
            username: null,
            userId: "usr_123456",
            serverName: "Alpha");
        Assert.True(locked.ShowLeaveServerButton);
        Assert.True(locked.ShowVaultLockedIndicator);
        Assert.Equal("Member · Alpha", locked.StatusDisplayLabel);
        Assert.DoesNotContain("usr_", locked.StatusDisplayLabel, StringComparison.Ordinal);
    }

    // -----------------------------------------------------------------------
    // 2. Display Label Precedence & Zero usr_ Leaks
    // -----------------------------------------------------------------------

    [Fact]
    public void PreferredDisplayLabel_AndDirectMessageHelpers_SuppressRawUsrIds()
    {
        Assert.Equal("Alice Display", ResolvedIdentitySummary.ResolvePreferredDisplayLabel("Alice Display", "alice", "usr_123", isGuest: false));
        Assert.Equal("alice", ResolvedIdentitySummary.ResolvePreferredDisplayLabel("usr_123", "@alice", "usr_123", isGuest: false));
        Assert.Equal("alice", ResolvedIdentitySummary.ResolvePreferredDisplayLabel("   ", "alice", "usr_123", isGuest: false));
        Assert.Equal("Member", ResolvedIdentitySummary.ResolvePreferredDisplayLabel("usr_123", null, "usr_123", isGuest: false));
        Assert.Equal("Member", ResolvedIdentitySummary.ResolvePreferredDisplayLabel("", "usr_abc", "usr_123", isGuest: false));
        Assert.Equal("guest-42", ResolvedIdentitySummary.ResolvePreferredDisplayLabel("", null, "guest-42", isGuest: true));
        Assert.Equal("Guest", ResolvedIdentitySummary.ResolvePreferredDisplayLabel("", null, "", isGuest: true));

        Assert.Null(ResolvedIdentitySummary.ResolvePreferredHandle(null, "usr_123"));
        Assert.Equal("alice", ResolvedIdentitySummary.ResolvePreferredHandle("@alice", "usr_123"));
        Assert.Equal("guest-42", ResolvedIdentitySummary.ResolvePreferredHandle(null, "guest-42"));

        Assert.Equal("Online", DirectMessageDisplayHelper.ResolveSubtitle(null, "usr_123", isOnline: true));
        Assert.Equal("Offline", DirectMessageDisplayHelper.ResolveSubtitle(null, "usr_123", isOnline: false));
        Assert.Equal("@alice · Online", DirectMessageDisplayHelper.ResolveSubtitle("alice", "usr_123", isOnline: true));
        Assert.Equal("Member", DirectMessageDisplayHelper.ResolveTitle("usr_123", null, "usr_123"));

        var accountBookmark = new ServerBookmark(
            Id: "b1",
            Name: "Alpha",
            BaseUrl: ServerAUrl,
            Identity: "usr_123",
            DisplayName: "usr_123",
            AuthMode: BookmarkAuthModes.Account,
            SavedUsername: "alice",
            RememberPassword: true);
        string meta = DirectMessageDisplayHelper.FormatWelcomeServerMeta(accountBookmark);
        Assert.Equal($"alice · {ServerAUrl}", meta);
        Assert.DoesNotContain("usr_", meta, StringComparison.Ordinal);
        Assert.DoesNotContain("@usr_", meta, StringComparison.Ordinal);

        var bareUsrBookmark = accountBookmark with { SavedUsername = null };
        string bareMeta = DirectMessageDisplayHelper.FormatWelcomeServerMeta(bareUsrBookmark);
        Assert.Equal($"Member · {ServerAUrl}", bareMeta);
        Assert.DoesNotContain("usr_", bareMeta, StringComparison.Ordinal);
    }

    // -----------------------------------------------------------------------
    // 3. Disconnect Preserves Credentials vs Sign Out Wipes Session & Password
    // -----------------------------------------------------------------------

    [Fact]
    public async Task DisconnectAsync_PreservesSessionAndRememberedPassword_WhileLogoutWipesBoth()
    {
        var vault = new InMemoryAuthCredentialStore();
        var bookmarkStore = new InMemoryBookmarkStore
        {
            Saved =
            [
                new ServerBookmark("b1", "Alpha", ServerAUrl, "alice", "Alice", BookmarkAuthModes.Account, "alice", RememberPassword: true),
            ],
        };
        var transport = new StubVoiceTransport();
        var logoutCalls = 0;

        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse([MakeChannel()])));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            if (path == "/api/v1/auth/session") return Task.FromResult(JsonResp(HttpStatusCode.Created, MakeSessionResponse()));
            if (path == "/api/v1/auth/logout")
            {
                Interlocked.Increment(ref logoutCalls);
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NoContent));
            }
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", path));
        });

        using var store = new MumboSessionStore(
            transport,
            bookmarkStore: bookmarkStore,
            clientFactory: _ => client,
            authCredentialStore: vault,
            nowProvider: () => BaseNow);

        await store.ConnectAsync(bookmarkStore.Saved[0], autoJoinChannelId: null, accountPassword: FakePassword, rememberPassword: true);
        Assert.True(store.IsSignedInToServerAccount);
        Assert.True(store.HasRememberedPassword(ServerAUrl));
        Assert.NotNull(vault.LoadAuthSession(ServerAUrl));
        Assert.Equal(FakePassword, vault.LoadAccountPasswordRecord(ServerAUrl)?.Password);
        Assert.Equal("alice", vault.LoadAccountPasswordRecord(ServerAUrl)?.NormalizedUsername);

        // Leave Server / Disconnect must NOT revoke or delete session or remembered password.
        await store.DisconnectAsync();
        Assert.False(store.IsConnected);
        Assert.False(store.IsBusy);
        Assert.Equal(0, logoutCalls);
        Assert.NotNull(vault.LoadAuthSession(ServerAUrl));
        Assert.Equal(FakePassword, vault.LoadAccountPasswordRecord(ServerAUrl)?.Password);
        Assert.True(store.HasRememberedPassword(ServerAUrl));
        Assert.True(bookmarkStore.Saved[0].RememberPassword);

        // Reconnect and execute explicit Sign Out (even with includePassphrase: false).
        await store.ConnectAsync(bookmarkStore.Saved[0]);
        await store.LogoutAndClearCredentialsAsync(includePassphrase: false, keepConnectedAsGuest: false);
        Assert.Equal(1, logoutCalls);
        Assert.False(store.IsConnected);
        Assert.False(store.IsBusy);
        Assert.Null(vault.LoadAuthSession(ServerAUrl));
        Assert.Null(vault.LoadAccountPasswordRecord(ServerAUrl));
        Assert.False(store.HasRememberedPassword(ServerAUrl));
        Assert.False(bookmarkStore.Saved[0].RememberPassword);
    }

    // -----------------------------------------------------------------------
    // 4. Pre-Speculative Restore, <= 60s Auto-Refresh & Remembered Re-Auth
    // -----------------------------------------------------------------------

    [Fact]
    public async Task ConnectAsync_RefreshesNearExpiryTokenBeforeSpeculativeJoin_AndPersistsRotation()
    {
        var vault = new InMemoryAuthCredentialStore();
        var transport = new StubVoiceTransport();
        var sequence = new List<string>();
        string? joinAuthHeader = null;
        string? joinDisplayName = null;

        vault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(
                displayName: "usr_alice_962",
                username: "alice",
                accessExpiresAt: BaseNow.AddSeconds(59).ToString("O"))));

        MumboApiClient client = MakeClient(ServerAUrl, async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/auth/refresh")
            {
                lock (sequence) sequence.Add("refresh");
                return JsonResp(HttpStatusCode.OK, MakeSessionResponse(
                    displayName: "usr_alice_962",
                    username: "alice",
                    accessToken: FakeRotatedAccessToken,
                    refreshToken: FakeRotatedRefreshToken,
                    accessExpiresAt: BaseNow.AddMinutes(30).ToString("O")));
            }
            if (path == "/api/v1/channels/root/token")
            {
                lock (sequence) sequence.Add("join-token");
                joinAuthHeader = req.Headers.Authorization?.ToString();
                JoinTokenRequest? body = JsonSerializer.Deserialize<JoinTokenRequest>(await req.Content!.ReadAsStringAsync());
                joinDisplayName = body?.DisplayName;
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse("wss://lk.mumbo.test", FakeAccountJoinJwt, "root", "mumbo-root", "usr_alice_962", "alice", BaseNow.AddHours(1).ToString("O")));
            }
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, MakeServerInfo());
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, new ChannelsResponse([MakeChannel()]));
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") };
            return ErrorResp(HttpStatusCode.NotFound, "not_found", path);
        });

        using var store = new MumboSessionStore(
            transport,
            clientFactory: _ => client,
            authCredentialStore: vault,
            nowProvider: () => BaseNow);

        await store.ConnectAsync(
            new ServerBookmark("b1", "Alpha", ServerAUrl, "guest-alice", "Guest Alice"),
            autoJoinChannelId: "root");

        // Ensure speculative fetch completes.
        await store.JoinChannelAsync("root");

        Assert.Equal("refresh", sequence[0]);
        Assert.Contains("join-token", sequence);
        Assert.Equal($"Bearer {FakeRotatedAccessToken}", joinAuthHeader);
        Assert.Equal("alice", joinDisplayName);
        Assert.DoesNotContain("usr_", joinDisplayName ?? "", StringComparison.Ordinal);
        Assert.Equal(FakeRotatedAccessToken, vault.LoadAuthSession(ServerAUrl)?.AccessToken);
        Assert.Equal(FakeRotatedRefreshToken, vault.LoadAuthSession(ServerAUrl)?.RefreshToken);
        Assert.Equal("alice", store.EffectiveLocalDisplayName);
    }

    [Fact]
    public async Task ConnectAsync_DoesNotRefreshTokenBeyond60Seconds()
    {
        var vault = new InMemoryAuthCredentialStore();
        int refreshCalls = 0;

        vault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(accessExpiresAt: BaseNow.AddSeconds(61).ToString("O"))));

        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/auth/refresh")
            {
                Interlocked.Increment(ref refreshCalls);
                return Task.FromResult(ErrorResp(HttpStatusCode.InternalServerError, "unexpected", "should not refresh"));
            }
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse([MakeChannel()])));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", path));
        });

        using var store = new MumboSessionStore(
            new StubVoiceTransport(),
            clientFactory: _ => client,
            authCredentialStore: vault,
            nowProvider: () => BaseNow);

        await store.ConnectAsync(new ServerBookmark("b1", "Alpha", ServerAUrl, "guest", "Guest"));
        Assert.Equal(0, refreshCalls);
        Assert.True(store.IsSignedInToServerAccount);
    }

    [Fact]
    public async Task ConnectAsync_OnRevokedRefreshToken_ReauthenticatesWithOwnerBoundPassword_AndFailsClosedOnMissingOrMismatchedOwner()
    {
        var vault = new InMemoryAuthCredentialStore();
        int loginCalls = 0;

        vault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(username: "alice", accessExpiresAt: BaseNow.AddSeconds(-10).ToString("O"))));
        vault.SaveAccountPasswordRecord(ServerAUrl, "alice", FakePassword);

        MumboApiClient client = MakeClient(ServerAUrl, async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/auth/refresh")
                return ErrorResp(HttpStatusCode.Unauthorized, "refresh_revoked", "revoked");
            if (path == "/api/v1/auth/session")
            {
                Interlocked.Increment(ref loginCalls);
                AuthSessionRequest? body = JsonSerializer.Deserialize<AuthSessionRequest>(await req.Content!.ReadAsStringAsync());
                Assert.Equal("local_login", body?.Mode);
                Assert.Equal("alice", body?.Username);
                Assert.Equal(FakePassword, body?.Password);
                return JsonResp(HttpStatusCode.Created, MakeSessionResponse(
                    username: "alice",
                    accessToken: FakeReauthAccessToken,
                    refreshToken: FakeReauthRefreshToken));
            }
            if (path == "/healthz") return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            if (path == "/api/v1/server") return JsonResp(HttpStatusCode.OK, MakeServerInfo());
            if (path == "/api/v1/channels") return JsonResp(HttpStatusCode.OK, new ChannelsResponse([MakeChannel()]));
            if (path == "/api/v1/presence") return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            if (path == "/api/v1/events") return new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") };
            return ErrorResp(HttpStatusCode.NotFound, "not_found", path);
        });

        var bookmark = new ServerBookmark("b1", "Alpha", ServerAUrl, "alice", "Alice", BookmarkAuthModes.Account, "alice", RememberPassword: true);
        using var store = new MumboSessionStore(
            new StubVoiceTransport(),
            bookmarkStore: new InMemoryBookmarkStore { Saved = [bookmark] },
            clientFactory: _ => client,
            authCredentialStore: vault,
            nowProvider: () => BaseNow);

        await store.ConnectAsync(bookmark);
        Assert.Equal(1, loginCalls);
        Assert.Equal(FakeReauthAccessToken, vault.LoadAuthSession(ServerAUrl)?.AccessToken);

        // Missing owner metadata must strictly fail closed (never send unbound password).
        var missingOwnerVault = new InMemoryAuthCredentialStore();
        missingOwnerVault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(username: "alice", accessExpiresAt: BaseNow.AddSeconds(-10).ToString("O"))));
        missingOwnerVault.SaveAccountPassword(ServerAUrl, FakePassword); // intentionally no owner username

        int unboundLoginCalls = 0;
        MumboApiClient rejectClient = MakeClient(ServerAUrl, (req, _) =>
        {
            if (req.RequestUri!.AbsolutePath == "/api/v1/auth/refresh")
                return Task.FromResult(ErrorResp(HttpStatusCode.Unauthorized, "refresh_expired", "expired"));
            if (req.RequestUri!.AbsolutePath == "/api/v1/auth/session")
                Interlocked.Increment(ref unboundLoginCalls);
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", "missing"));
        });
        using var missingOwnerStore = new MumboSessionStore(
            new StubVoiceTransport(),
            bookmarkStore: new InMemoryBookmarkStore { Saved = [bookmark] },
            clientFactory: _ => rejectClient,
            authCredentialStore: missingOwnerVault,
            nowProvider: () => BaseNow);

        await Assert.ThrowsAsync<InvalidOperationException>(() => missingOwnerStore.ConnectAsync(bookmark));
        Assert.Equal(0, unboundLoginCalls);

        // Even without a cached session, an unbound password record (missing owner) must fail closed in prompt check.
        var unboundOnlyVault = new InMemoryAuthCredentialStore();
        unboundOnlyVault.SaveAccountPassword(ServerAUrl, FakePassword);
        using var unboundOnlyStore = new MumboSessionStore(
            new StubVoiceTransport(),
            bookmarkStore: new InMemoryBookmarkStore { Saved = [bookmark] },
            clientFactory: _ => rejectClient,
            authCredentialStore: unboundOnlyVault,
            nowProvider: () => BaseNow);
        Assert.False(unboundOnlyStore.CanReconnectAccountWithoutPrompt(bookmark));

        // Mismatched owner metadata ("alice" stored, "bob" bookmark) must strictly fail closed.
        var mismatchedVault = new InMemoryAuthCredentialStore();
        mismatchedVault.SaveAccountPasswordRecord(ServerAUrl, "alice", FakePassword);
        var bobBookmark = new ServerBookmark("b-bob", "Alpha", ServerAUrl, "bob", "Bob", BookmarkAuthModes.Account, "bob", RememberPassword: true);
        using var mismatchStore = new MumboSessionStore(
            new StubVoiceTransport(),
            bookmarkStore: new InMemoryBookmarkStore { Saved = [bobBookmark] },
            clientFactory: _ => rejectClient,
            authCredentialStore: mismatchedVault,
            nowProvider: () => BaseNow);

        Assert.False(mismatchStore.CanReconnectAccountWithoutPrompt(bobBookmark));
        await Assert.ThrowsAsync<InvalidOperationException>(() => mismatchStore.ConnectAsync(bobBookmark));
        Assert.Equal(0, unboundLoginCalls);

        // Account bookmark with empty SavedUsername must fail closed in CanReconnectAccountWithoutPrompt
        // even when a valid session or owner-bound password exists for the same canonical URL.
        var emptyUserBookmark = bookmark with { SavedUsername = "   " };
        Assert.False(store.CanReconnectAccountWithoutPrompt(emptyUserBookmark));
    }

    // -----------------------------------------------------------------------
    // 5. ServerBookmark Backward Compatibility, Export Stripping & Ref-Count Cleanup
    // -----------------------------------------------------------------------

    [Fact]
    public void ServerBookmark_LegacyJsonDefaults_AndExportStripsAllSecrets()
    {
        string legacyJson = """[{"Id":"l1","Name":"Legacy","BaseUrl":"https://alpha.mumbo.test","Identity":"guest1","DisplayName":"Guest 1"}]""";
        List<ServerBookmark>? legacy = JsonSerializer.Deserialize<List<ServerBookmark>>(legacyJson);
        Assert.NotNull(legacy);
        Assert.Single(legacy!);
        Assert.Equal(BookmarkAuthModes.Guest, BookmarkAuthModes.Normalize(legacy![0].AuthMode));
        Assert.Null(legacy[0].SavedUsername);
        Assert.False(legacy[0].RememberPassword);

        var accountBookmark = new ServerBookmark(
            "a1", "Alpha", ServerAUrl, "alice", "Alice", BookmarkAuthModes.Account, "alice", RememberPassword: true);
        string exported = BookmarkExportHelper.SerializeForExport([accountBookmark]);
        Assert.Contains("\"rememberPassword\": false", exported, StringComparison.Ordinal);
        Assert.False(BookmarkExportHelper.ContainsForbiddenSecretKey(exported, out _));

        string dirtyJson = """
        {
          "bookmarks": [
            {
              "id": "a1",
              "name": "Alpha",
              "baseUrl": "https://alpha.mumbo.test",
              "identity": "alice",
              "displayName": "Alice",
              "authMode": "account",
              "savedUsername": "alice",
              "rememberPassword": true,
              "password": "LEAK",
              "access_token": "LEAK_AT",
              "refresh_token": "LEAK_RT",
              "unknownExtra": "DROP"
            }
          ]
        }
        """;
        Assert.True(BookmarkExportHelper.ContainsForbiddenSecretKey(dirtyJson, out string? key));
        Assert.Equal("password", key);

        string stripped = BookmarkExportHelper.StripSecretsFromRawJson(dirtyJson);
        Assert.DoesNotContain("LEAK", stripped, StringComparison.Ordinal);
        Assert.DoesNotContain("unknownExtra", stripped, StringComparison.Ordinal);
        Assert.Contains("\"rememberPassword\": false", stripped, StringComparison.Ordinal);
        Assert.False(BookmarkExportHelper.ContainsForbiddenSecretKey(stripped, out _));
    }

    [Fact]
    public async Task MultiBookmarkSameUrl_RefCountedCleanup_AndGuestQuickConnectPreservesPassword()
    {
        var vault = new InMemoryAuthCredentialStore();
        var bm1 = new ServerBookmark("b1", "Alpha 1", ServerAUrl, "alice", "Alice", BookmarkAuthModes.Account, "alice", RememberPassword: true);
        var bm2 = new ServerBookmark("b2", "Alpha 2", "https://alpha.mumbo.test/", "alice", "Alice Alt", BookmarkAuthModes.Account, "alice", RememberPassword: true);
        var bmStore = new InMemoryBookmarkStore { Saved = [bm1, bm2] };

        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse([MakeChannel()])));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", path));
        });

        using var store = new MumboSessionStore(
            new StubVoiceTransport(),
            bookmarkStore: bmStore,
            clientFactory: _ => client,
            authCredentialStore: vault,
            nowProvider: () => BaseNow);

        store.SaveBookmarkWithPassword(bm1, FakePassword, rememberPassword: true);
        Assert.Equal(FakePassword, vault.LoadAccountPassword(ServerAUrl));

        // Guest Quick Connect passes rememberPassword: null and must NOT clear Alice's password.
        var guestQuick = new ServerBookmark("active", ServerAUrl, ServerAUrl, "visitor", "Visitor", BookmarkAuthModes.Guest);
        await store.ConnectAsync(guestQuick, autoJoinChannelId: null, accountPassword: null, rememberPassword: null);
        Assert.Equal(FakePassword, vault.LoadAccountPassword(ServerAUrl));

        // Deleting one of two opted-in bookmarks must keep the shared password.
        store.RemoveBookmark("b1");
        Assert.Equal(FakePassword, vault.LoadAccountPassword(ServerAUrl));

        // Turning off RememberPassword on the last opted-in bookmark deletes it immediately.
        store.SaveBookmarkWithPassword(bm2 with { RememberPassword = false }, accountPassword: null, rememberPassword: false);
        Assert.Null(vault.LoadAccountPassword(ServerAUrl));

        // Saving a different user on the same URL resets the previous user's bookmark flag.
        store.SaveBookmarkWithPassword(bm2 with { RememberPassword = true }, FakePassword, rememberPassword: true);
        var bobBm = new ServerBookmark("b-bob", "Alpha Bob", ServerAUrl, "bob", "Bob", BookmarkAuthModes.Account, "bob", RememberPassword: true);
        store.SaveBookmarkWithPassword(bobBm, FakePasswordBob, rememberPassword: true);
        Assert.Equal("bob", vault.LoadAccountPasswordRecord(ServerAUrl)?.NormalizedUsername);
        Assert.False(store.Bookmarks.First(b => b.Id == "b2").RememberPassword);
    }

    [Fact]
    public void HydrateSavedIdentities_IsPassiveAndSecretFree()
    {
        var vault = new InMemoryAuthCredentialStore();
        vault.SaveAuthSession(StoredAuthSession.FromResponse(ServerAUrl, MakeSessionResponse(displayName: "usr_hidden", username: "alice")));
        vault.SaveAccountPasswordRecord(ServerAUrl, "alice", FakePassword);
        var bm = new ServerBookmark("b1", "Alpha", ServerAUrl, "alice", "Alice", BookmarkAuthModes.Account, "alice", RememberPassword: true);

        using var store = new MumboSessionStore(
            new StubVoiceTransport(),
            bookmarkStore: new InMemoryBookmarkStore { Saved = [bm] },
            clientFactory: _ => throw new InvalidOperationException("No network calls allowed during hydration."),
            authCredentialStore: vault);

        IReadOnlyList<ResolvedIdentitySummary> hydrated = store.HydrateSavedIdentities();
        Assert.Single(hydrated);
        Assert.Equal("alice", hydrated[0].PreferredDisplayLabel);
        Assert.DoesNotContain(FakePassword, hydrated[0].ToString(), StringComparison.Ordinal);
        Assert.DoesNotContain(FakeAccessToken, hydrated[0].ToString(), StringComparison.Ordinal);
        Assert.True(store.HasRememberedPassword(ServerAUrl));
    }

    [Fact]
    public void HydrateSavedIdentities_WhenEmptyOrSignedOut_RaisesZeroPropertyChangedOnRepeatedCalls()
    {
        var vault = new InMemoryAuthCredentialStore();
        var bm = new ServerBookmark("b1", "Alpha", ServerAUrl, "alice", "Alice", BookmarkAuthModes.Guest);
        using var store = new MumboSessionStore(
            new StubVoiceTransport(),
            bookmarkStore: new InMemoryBookmarkStore { Saved = [bm] },
            clientFactory: _ => throw new InvalidOperationException("No network calls allowed during hydration."),
            authCredentialStore: vault);

        var changedProperties = new List<string?>();
        store.PropertyChanged += (_, e) => changedProperties.Add(e.PropertyName);

        Assert.Empty(store.HydrateSavedIdentities());
        Assert.Empty(changedProperties);

        Assert.Empty(store.HydrateSavedIdentities([ServerBUrl]));
        Assert.Empty(store.HydrateSavedIdentities([ServerAUrl, ServerBUrl]));
        Assert.Empty(changedProperties);
    }

    [Fact]
    public void HydrateSavedIdentities_WhenSignedInWithFreshRolesInstances_IsIdempotentAndDetectsRealChanges()
    {
        var vault = new FreshInstanceAuthCredentialStore();
        StoredAuthSession initialSession = StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(displayName: "Alice Display", username: "alice"),
            roles: ["member", "moderator"]);
        vault.SaveAuthSession(initialSession);
        var bm = new ServerBookmark("b1", "Alpha", ServerAUrl, "alice", "Alice", BookmarkAuthModes.Account, "alice", RememberPassword: true);

        using var store = new MumboSessionStore(
            new StubVoiceTransport(),
            bookmarkStore: new InMemoryBookmarkStore { Saved = [bm] },
            clientFactory: _ => throw new InvalidOperationException("No network calls allowed during hydration."),
            authCredentialStore: vault);

        var changedProperties = new List<string?>();
        store.PropertyChanged += (_, e) => changedProperties.Add(e.PropertyName);

        // Initial hydration populates the cache and notifies once (10 identity/auth properties).
        IReadOnlyList<ResolvedIdentitySummary> first = store.HydrateSavedIdentities();
        Assert.Single(first);
        Assert.NotEmpty(changedProperties);
        Assert.Contains(nameof(MumboSessionStore.ResolvedIdentity), changedProperties);
        changedProperties.Clear();

        // Repeated calls return fresh StoredAuthSession and Roles list instances with identical elements.
        int loadsBefore = vault.LoadSessionCalls;
        IReadOnlyList<ResolvedIdentitySummary> second = store.HydrateSavedIdentities();
        IReadOnlyList<ResolvedIdentitySummary> third = store.HydrateSavedIdentities();
        Assert.Equal(loadsBefore + 2, vault.LoadSessionCalls);
        Assert.NotSame(first[0].Roles, second[0].Roles);
        Assert.NotSame(second[0].Roles, third[0].Roles);
        Assert.Empty(changedProperties);

        // Remembered-password flag false -> true notifies; repeat stays silent; true -> false notifies.
        vault.SaveAccountPasswordRecord(ServerAUrl, "alice", FakePassword);
        store.HydrateSavedIdentities();
        Assert.Contains(nameof(MumboSessionStore.RememberedPasswordServerUrls), changedProperties);
        changedProperties.Clear();
        store.HydrateSavedIdentities();
        Assert.Empty(changedProperties);

        vault.DeleteAccountPassword(ServerAUrl);
        store.HydrateSavedIdentities();
        Assert.Contains(nameof(MumboSessionStore.RememberedPasswordServerUrls), changedProperties);
        changedProperties.Clear();
        store.HydrateSavedIdentities();
        Assert.Empty(changedProperties);

        // Scalar identity field change notifies; repeat stays silent.
        vault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(displayName: "Alice Renamed", username: "alice"),
            roles: ["member", "moderator"]));
        store.HydrateSavedIdentities();
        Assert.Contains(nameof(MumboSessionStore.ResolvedIdentity), changedProperties);
        changedProperties.Clear();
        store.HydrateSavedIdentities();
        Assert.Empty(changedProperties);

        // Roles element value change notifies.
        vault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(displayName: "Alice Renamed", username: "alice"),
            roles: ["member", "admin"]));
        store.HydrateSavedIdentities();
        Assert.Contains(nameof(MumboSessionStore.ResolvedIdentity), changedProperties);
        changedProperties.Clear();

        // Roles order change notifies.
        vault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(displayName: "Alice Renamed", username: "alice"),
            roles: ["admin", "member"]));
        store.HydrateSavedIdentities();
        Assert.Contains(nameof(MumboSessionStore.ResolvedIdentity), changedProperties);
        changedProperties.Clear();

        // Roles count change notifies.
        vault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(displayName: "Alice Renamed", username: "alice"),
            roles: ["admin"]));
        store.HydrateSavedIdentities();
        Assert.Contains(nameof(MumboSessionStore.ResolvedIdentity), changedProperties);
        changedProperties.Clear();

        // Roles casing change notifies (ordinal comparison).
        vault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(displayName: "Alice Renamed", username: "alice"),
            roles: ["Admin"]));
        store.HydrateSavedIdentities();
        Assert.Contains(nameof(MumboSessionStore.ResolvedIdentity), changedProperties);
        changedProperties.Clear();

        // Repeat with unchanged state stays silent.
        store.HydrateSavedIdentities();
        Assert.Empty(changedProperties);
    }

    [Fact]
    public void HydrateSavedIdentities_DetectsLockAndUnlockTransitions_AndPartialLockIsIdempotent()
    {
        var vault = new FreshInstanceAuthCredentialStore();
        vault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(displayName: "Alice Display", username: "alice"),
            roles: ["member"]));
        var bm = new ServerBookmark("b1", "Alpha", ServerAUrl, "alice", "Alice", BookmarkAuthModes.Account, "alice");

        using var store = new MumboSessionStore(
            new StubVoiceTransport(),
            bookmarkStore: new InMemoryBookmarkStore { Saved = [bm] },
            clientFactory: _ => throw new InvalidOperationException("No network calls allowed during hydration."),
            authCredentialStore: vault);

        var changedProperties = new List<string?>();
        store.PropertyChanged += (_, e) => changedProperties.Add(e.PropertyName);

        store.HydrateSavedIdentities();
        Assert.False(store.IsServerCredentialStoreLocked(ServerAUrl));
        Assert.False(store.GetIdentitySummary(ServerAUrl)?.IsCredentialStoreLocked);
        changedProperties.Clear();

        // Unlocked -> locked notifies once and marks cached identity locked; repeat stays silent.
        vault.LockAll = true;
        store.HydrateSavedIdentities();
        Assert.True(store.IsServerCredentialStoreLocked(ServerAUrl));
        Assert.True(store.GetIdentitySummary(ServerAUrl)?.IsCredentialStoreLocked);
        Assert.Contains(nameof(MumboSessionStore.IsCredentialStoreLocked), changedProperties);
        changedProperties.Clear();
        store.HydrateSavedIdentities();
        Assert.Empty(changedProperties);

        // Locked -> unlocked with session still present notifies once and clears locked flag.
        vault.LockAll = false;
        store.HydrateSavedIdentities();
        Assert.False(store.IsServerCredentialStoreLocked(ServerAUrl));
        Assert.False(store.GetIdentitySummary(ServerAUrl)?.IsCredentialStoreLocked);
        Assert.Contains(nameof(MumboSessionStore.IsCredentialStoreLocked), changedProperties);
        changedProperties.Clear();
        store.HydrateSavedIdentities();
        Assert.Empty(changedProperties);

        // Locked -> unlocked when session disappeared while locked also clears cached locked flag.
        vault.LockAll = true;
        store.HydrateSavedIdentities();
        Assert.True(store.GetIdentitySummary(ServerAUrl)?.IsCredentialStoreLocked);
        changedProperties.Clear();

        vault.DeleteAuthSessionDirect(ServerAUrl);
        vault.LockAll = false;
        store.HydrateSavedIdentities();
        Assert.False(store.IsServerCredentialStoreLocked(ServerAUrl));
        Assert.False(store.GetIdentitySummary(ServerAUrl)?.IsCredentialStoreLocked);
        Assert.Contains(nameof(MumboSessionStore.IsCredentialStoreLocked), changedProperties);
        changedProperties.Clear();
        store.HydrateSavedIdentities();
        Assert.Empty(changedProperties);

        // Partial lock (HasAccountPassword throws transient lock while LoadAuthSession succeeds) stays idempotent.
        vault.SaveAuthSession(StoredAuthSession.FromResponse(
            ServerAUrl,
            MakeSessionResponse(displayName: "Alice Display", username: "alice"),
            roles: ["member"]));
        vault.LockHasAccountPasswordOnly = true;
        IReadOnlyList<ResolvedIdentitySummary> partialFirst = store.HydrateSavedIdentities();
        Assert.Single(partialFirst);
        Assert.True(partialFirst[0].IsCredentialStoreLocked);
        Assert.True(store.GetIdentitySummary(ServerAUrl)?.IsCredentialStoreLocked);
        Assert.Contains(nameof(MumboSessionStore.IsCredentialStoreLocked), changedProperties);
        changedProperties.Clear();
        store.HydrateSavedIdentities();
        Assert.Empty(changedProperties);
    }

    [Fact]
    public void AreIdentitySummariesEqual_HandlesNullAndEmptyRolesSafely()
    {
        var baseSummary = new ResolvedIdentitySummary(
            CanonicalServerUrl: ServerAUrl,
            UserId: "usr_alice_962",
            DisplayName: "Alice",
            Username: "alice",
            Provider: "local",
            AuthMethod: "local_login",
            Roles: [],
            HasStoredCredentials: true,
            IsCredentialStoreLocked: false);
        var nullRolesSummary = baseSummary with { Roles = null! };
        var freshEmptyRolesSummary = baseSummary with { Roles = new List<string>() };
        var differentRolesSummary = baseSummary with { Roles = ["member"] };

        Assert.True(MumboSessionStore.AreIdentitySummariesEqual(baseSummary, baseSummary));
        Assert.True(MumboSessionStore.AreIdentitySummariesEqual(null, null));
        Assert.False(MumboSessionStore.AreIdentitySummariesEqual(baseSummary, null));
        Assert.True(MumboSessionStore.AreIdentitySummariesEqual(baseSummary, nullRolesSummary));
        Assert.True(MumboSessionStore.AreIdentitySummariesEqual(baseSummary, freshEmptyRolesSummary));
        Assert.False(MumboSessionStore.AreIdentitySummariesEqual(baseSummary, differentRolesSummary));
    }

    private sealed class FreshInstanceAuthCredentialStore : IAuthCredentialStore
    {
        private readonly InMemoryAuthCredentialStore _inner = new();

        public bool LockAll
        {
            get => _inner.IsLocked;
            set => _inner.IsLocked = value;
        }

        public bool LockHasAccountPasswordOnly { get; set; }

        public int LoadSessionCalls { get; private set; }

        public StoredAuthSession? LoadAuthSession(string serverUrl)
        {
            LoadSessionCalls++;
            StoredAuthSession? loaded = _inner.LoadAuthSession(serverUrl);
            if (loaded is null)
            {
                return null;
            }

            // Always return a fresh StoredAuthSession and fresh Roles list instance to mimic DPAPI deserialization.
            return loaded with
            {
                User = loaded.User with { },
                Roles = new List<string>(loaded.Roles),
            };
        }

        public void SaveAuthSession(StoredAuthSession session) => _inner.SaveAuthSession(session);

        public void DeleteAuthSession(string serverUrl) => _inner.DeleteAuthSession(serverUrl);

        public void DeleteAuthSessionDirect(string serverUrl)
        {
            bool wasLocked = _inner.IsLocked;
            _inner.IsLocked = false;
            try
            {
                _inner.DeleteAuthSession(serverUrl);
            }
            finally
            {
                _inner.IsLocked = wasLocked;
            }
        }

        public string? LoadServerPassphrase(string serverUrl) => _inner.LoadServerPassphrase(serverUrl);

        public void SaveServerPassphrase(string serverUrl, string passphrase) => _inner.SaveServerPassphrase(serverUrl, passphrase);

        public void DeleteServerPassphrase(string serverUrl) => _inner.DeleteServerPassphrase(serverUrl);

        public string? LoadAccountPassword(string serverUrl) => _inner.LoadAccountPassword(serverUrl);

        public void SaveAccountPassword(string serverUrl, string password) => _inner.SaveAccountPassword(serverUrl, password);

        public void DeleteAccountPassword(string serverUrl) => _inner.DeleteAccountPassword(serverUrl);

        public bool HasAccountPassword(string serverUrl)
        {
            if (LockHasAccountPasswordOnly)
            {
                throw new AuthCredentialStoreException(
                    "Simulated transient vault lock.",
                    isTransientLock: true);
            }

            return _inner.HasAccountPassword(serverUrl);
        }

        public StoredAccountPassword? LoadAccountPasswordRecord(string serverUrl) => _inner.LoadAccountPasswordRecord(serverUrl);

        public void SaveAccountPasswordRecord(string serverUrl, string normalizedUsername, string password) =>
            _inner.SaveAccountPasswordRecord(serverUrl, normalizedUsername, password);
    }

    // -----------------------------------------------------------------------
    // 6. Pre-Connect Account Mode (Zero Guest Flash), Rollback & Stale Guard
    // -----------------------------------------------------------------------

    [Fact]
    public async Task ConnectAsync_PreConnectAccountMode_HasZeroGuestJoinTokenOrDoubleJoin()
    {
        var vault = new InMemoryAuthCredentialStore();
        var tokenAuthHeaders = new List<string?>();
        int loginCalls = 0;

        MumboApiClient client = MakeClient(ServerAUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/auth/session")
            {
                Interlocked.Increment(ref loginCalls);
                return Task.FromResult(JsonResp(HttpStatusCode.Created, MakeSessionResponse()));
            }
            if (path == "/api/v1/channels/root/token")
            {
                lock (tokenAuthHeaders) tokenAuthHeaders.Add(req.Headers.Authorization?.ToString());
                return Task.FromResult(JsonResp(HttpStatusCode.OK, new JoinTokenResponse("wss://lk.mumbo.test", FakeAccountJoinJwt, "root", "mumbo-root", "usr_alice_962", "Alice Display", BaseNow.AddHours(1).ToString("O"))));
            }
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo()));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse([MakeChannel()])));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", path));
        });

        using var store = new MumboSessionStore(
            new StubVoiceTransport(),
            clientFactory: _ => client,
            authCredentialStore: vault,
            nowProvider: () => BaseNow);

        var bookmark = new ServerBookmark("b1", "Alpha", ServerAUrl, "alice", "Alice Display", BookmarkAuthModes.Account, "alice", RememberPassword: false);
        await store.ConnectAsync(bookmark, autoJoinChannelId: "root", accountPassword: FakePassword, rememberPassword: false);
        await store.JoinChannelAsync("root");

        Assert.Equal(1, loginCalls);
        Assert.Single(tokenAuthHeaders);
        Assert.Equal($"Bearer {FakeAccessToken}", tokenAuthHeaders[0]);
        Assert.Null(vault.LoadAccountPassword(ServerAUrl));
    }

    [Fact]
    public async Task ConnectAsync_ServerBFailure_PreservesServerAAuthContext_AndDisconnectMidConnectIgnoresStaleReply()
    {
        var vault = new InMemoryAuthCredentialStore();
        var serverBLoginStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseServerBLogin = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        bool serverBFail = true;

        MumboApiClient clientA = MakeClient(ServerAUrl, (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/auth/session") return Task.FromResult(JsonResp(HttpStatusCode.Created, MakeSessionResponse()));
            if (path == "/healthz") return Task.FromResult(JsonResp(HttpStatusCode.OK, new HealthResponse("ok")));
            if (path == "/api/v1/server") return Task.FromResult(JsonResp(HttpStatusCode.OK, MakeServerInfo("Alpha")));
            if (path == "/api/v1/channels") return Task.FromResult(JsonResp(HttpStatusCode.OK, new ChannelsResponse([MakeChannel()])));
            if (path == "/api/v1/presence") return Task.FromResult(JsonResp(HttpStatusCode.OK, new PresenceResponse([])));
            if (path == "/api/v1/events") return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK) { Content = new StringContent("", Encoding.UTF8, "text/event-stream") });
            return Task.FromResult(ErrorResp(HttpStatusCode.NotFound, "not_found", path));
        });

        MumboApiClient clientB = MakeClient(ServerBUrl, async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/auth/session")
            {
                if (serverBFail)
                {
                    return ErrorResp(HttpStatusCode.Unauthorized, "invalid_credentials", "bad password");
                }

                serverBLoginStarted.TrySetResult();
                await releaseServerBLogin.Task;
                return JsonResp(HttpStatusCode.Created, MakeSessionResponse(userId: "usr_bob", displayName: "Bob", username: "bob"));
            }
            return ErrorResp(HttpStatusCode.NotFound, "not_found", path);
        });

        using var store = new MumboSessionStore(
            new StubVoiceTransport(),
            clientFactory: url => url.StartsWith(ServerBUrl, StringComparison.OrdinalIgnoreCase) ? clientB : clientA,
            authCredentialStore: vault,
            nowProvider: () => BaseNow);

        var bookmarkA = new ServerBookmark("a1", "Alpha", ServerAUrl, "alice", "Alice", BookmarkAuthModes.Account, "alice");
        await store.ConnectAsync(bookmarkA, autoJoinChannelId: null, accountPassword: FakePassword, rememberPassword: false);
        Assert.True(store.IsConnected);
        Assert.True(store.IsSignedInToServerAccount);
        Assert.Equal("usr_alice_962", store.EffectiveLocalIdentity);

        // Failing Server B connect must roll back / preserve Server A's active auth context.
        var bookmarkB = new ServerBookmark("b1", "Beta", ServerBUrl, "bob", "Bob", BookmarkAuthModes.Account, "bob");
        await Assert.ThrowsAsync<MumboApiException>(() =>
            store.ConnectAsync(bookmarkB, autoJoinChannelId: null, accountPassword: FakePasswordBob, rememberPassword: false));
        Assert.True(store.IsConnected);
        Assert.True(store.IsSignedInToServerAccount);
        Assert.Equal("usr_alice_962", store.EffectiveLocalIdentity);
        Assert.Equal(ServerAUrl, store.ActiveBookmark?.BaseUrl);

        // Disconnecting mid-connect must immediately unlock IsBusy and reject stale login completion.
        serverBFail = false;
        Task connectBTask = store.ConnectAsync(bookmarkB, autoJoinChannelId: null, accountPassword: FakePasswordBob, rememberPassword: false);
        await serverBLoginStarted.Task;
        Assert.True(store.IsBusy);
        await store.DisconnectAsync();
        Assert.False(store.IsBusy);
        Assert.False(store.IsConnected);
        releaseServerBLogin.TrySetResult();
        await connectBTask;

        Assert.False(store.IsConnected);
        Assert.False(store.IsBusy);
        Assert.False(store.IsSignedInToServerAccount);
        Assert.Null(store.ActiveBookmark);
    }

    [Fact]
    public async Task ConnectAsync_WhenLogoutRunsMidConnect_UnlocksBusyAndIgnoresStaleSession()
    {
        var vault = new InMemoryAuthCredentialStore();
        var loginStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseLogin = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

        MumboApiClient client = MakeClient(ServerAUrl, async (req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (path == "/api/v1/auth/session")
            {
                loginStarted.TrySetResult();
                await releaseLogin.Task;
                return JsonResp(HttpStatusCode.Created, MakeSessionResponse());
            }
            if (path == "/api/v1/auth/logout")
            {
                return new HttpResponseMessage(HttpStatusCode.NoContent);
            }
            return ErrorResp(HttpStatusCode.NotFound, "not_found", path);
        });

        using var store = new MumboSessionStore(
            new StubVoiceTransport(),
            clientFactory: _ => client,
            authCredentialStore: vault,
            nowProvider: () => BaseNow);

        var bookmark = new ServerBookmark("a1", "Alpha", ServerAUrl, "alice", "Alice", BookmarkAuthModes.Account, "alice", RememberPassword: true);
        Task connectTask = store.ConnectAsync(bookmark, autoJoinChannelId: null, accountPassword: FakePassword, rememberPassword: true);
        await loginStarted.Task;
        Assert.True(store.IsBusy);

        await store.LogoutAndClearCredentialsAsync(serverUrl: ServerAUrl, includePassphrase: false);
        Assert.False(store.IsBusy);
        releaseLogin.TrySetResult();
        await connectTask;

        Assert.False(store.IsConnected);
        Assert.False(store.IsBusy);
        Assert.False(store.IsSignedInToServerAccount);
        Assert.Null(vault.LoadAuthSession(ServerAUrl));
        Assert.Null(vault.LoadAccountPassword(ServerAUrl));
    }
}
