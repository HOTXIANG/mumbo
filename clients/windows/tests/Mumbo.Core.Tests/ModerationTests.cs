using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class ModerationTests
{
    private const string FakeAdminToken = "adm_secret_9876543210_do_not_leak";
    private const string FakeJoinJwt = "eyJhbGciOiJIUzI1NiJ9.join-only-token.signature";
    private const string FakeCsrfToken = "csrf_secret_1122334455";
    private const string ServerBaseUrl = "https://mod.example.test";

    private static readonly JsonSerializerOptions JsonOptions = new()
    {
        PropertyNameCaseInsensitive = true,
    };

    // -----------------------------------------------------------------------
    // 1. DTO JSON Serialization & Deserialization (using JsonSerializer.Serialize)
    // -----------------------------------------------------------------------

    [Fact]
    public void AdminSessionResponse_RoundTripsAndRedactsCsrfInToString()
    {
        var original = new AdminSessionResponse(
            Subject: "ops-operator",
            Role: "admin",
            AuthMethod: "bearer",
            CsrfToken: FakeCsrfToken,
            ExpiresAt: "2026-12-27T00:00:00Z");

        string json = JsonSerializer.Serialize(original);
        using var doc = JsonDocument.Parse(json);
        Assert.Equal("ops-operator", doc.RootElement.GetProperty("subject").GetString());
        Assert.Equal("admin", doc.RootElement.GetProperty("role").GetString());
        Assert.Equal("bearer", doc.RootElement.GetProperty("auth_method").GetString());
        Assert.Equal(FakeCsrfToken, doc.RootElement.GetProperty("csrf_token").GetString());

        AdminSessionResponse? decoded = JsonSerializer.Deserialize<AdminSessionResponse>(json, JsonOptions);
        Assert.NotNull(decoded);
        Assert.Equal(AdminRole.Admin, decoded!.ParsedRole);
        Assert.DoesNotContain(FakeCsrfToken, decoded.ToString(), StringComparison.Ordinal);
        Assert.Contains("[REDACTED]", decoded.ToString(), StringComparison.Ordinal);
    }

    [Fact]
    public void AdminLoginRequest_RedactsTokenInToString()
    {
        var req = new AdminLoginRequest(FakeAdminToken);
        string text = req.ToString();
        Assert.DoesNotContain(FakeAdminToken, text, StringComparison.Ordinal);
        Assert.Contains("[REDACTED]", text, StringComparison.Ordinal);

        string json = JsonSerializer.Serialize(req);
        using var doc = JsonDocument.Parse(json);
        Assert.Equal(FakeAdminToken, doc.RootElement.GetProperty("token").GetString());
    }

    [Fact]
    public void AdminUpdateBanRequest_HandlesTriStateExpirySerialization()
    {
        var unchanged = new AdminUpdateBanRequest(Reason: "keep expiry", Expiry: AdminBanExpiryPatch.Unchanged, Version: 2);
        string unchangedJson = JsonSerializer.Serialize(unchanged);
        using (var doc = JsonDocument.Parse(unchangedJson))
        {
            Assert.False(doc.RootElement.TryGetProperty("expires_at", out _));
            Assert.Equal("keep expiry", doc.RootElement.GetProperty("reason").GetString());
            Assert.Equal(2, doc.RootElement.GetProperty("version").GetInt64());
        }

        var clearPermanent = new AdminUpdateBanRequest(Reason: "make permanent", Expiry: AdminBanExpiryPatch.ClearPermanent, Version: 3);
        string clearJson = JsonSerializer.Serialize(clearPermanent);
        using (var doc = JsonDocument.Parse(clearJson))
        {
            Assert.True(doc.RootElement.TryGetProperty("expires_at", out JsonElement exp));
            Assert.Equal(JsonValueKind.Null, exp.ValueKind);
        }

        var setExpiry = new AdminUpdateBanRequest(Expiry: AdminBanExpiryPatch.Set("2027-01-01T00:00:00Z"), Version: 4);
        string setJson = JsonSerializer.Serialize(setExpiry);
        using (var doc = JsonDocument.Parse(setJson))
        {
            Assert.Equal("2027-01-01T00:00:00Z", doc.RootElement.GetProperty("expires_at").GetString());
        }

        AdminUpdateBanRequest? roundTrip = JsonSerializer.Deserialize<AdminUpdateBanRequest>(clearJson, JsonOptions);
        Assert.NotNull(roundTrip);
        Assert.Equal(AdminBanExpiryPatchKind.ClearPermanent, roundTrip!.Expiry.Kind);
    }

    [Fact]
    public void AdminBan_And_RegisteredUser_And_RoleOverride_Dtos_RoundTrip()
    {
        var ban = new AdminBan(
            Id: "ban_01",
            Reason: "spam",
            Version: 5,
            CreatedAt: "2026-12-26T00:00:00Z",
            UpdatedAt: "2026-12-26T01:00:00Z",
            Identity: "troll",
            IpCidr: "203.0.113.0/24",
            ExpiresAt: null,
            CreatedBy: "admin");

        string banJson = JsonSerializer.Serialize(ban);
        AdminBan? decodedBan = JsonSerializer.Deserialize<AdminBan>(banJson, JsonOptions);
        Assert.NotNull(decodedBan);
        Assert.True(decodedBan!.IsPermanent);
        Assert.False(decodedBan.IsIpMasked);
        Assert.Equal("203.0.113.0/24", decodedBan.IpCidr);

        var maskedBan = ban with { IpCidr = "203.0.*.*/24" };
        Assert.True(maskedBan.IsIpMasked);

        var user = new RegisteredUser(
            Id: "usr_01",
            Identity: "maya",
            DisplayName: "Maya",
            Roles: ["moderator", "member"],
            Status: RegisteredUserStatusValues.Deactivated,
            Version: 7,
            CreatedAt: "2026-12-26T00:00:00Z",
            UpdatedAt: "2026-12-26T02:00:00Z");

        string userJson = JsonSerializer.Serialize(new RegisteredUserListResponse([user], 1));
        RegisteredUserListResponse? decodedUsers = JsonSerializer.Deserialize<RegisteredUserListResponse>(userJson, JsonOptions);
        Assert.NotNull(decodedUsers);
        Assert.Equal(1, decodedUsers!.Total);
        Assert.True(decodedUsers.Users[0].IsDeactivated);

        var overrides = new ChannelRoleOverridesResponse(
            ChannelId: "ops",
            InheritParent: false,
            Overrides: [new ChannelRoleOverride("member", false, [AclPermissionNames.Enter], [AclPermissionNames.Speak])],
            InheritedOverrides: [new InheritedChannelRoleOverride("root", new ChannelRoleOverride("guest", true, null, [AclPermissionNames.Move]))],
            Version: 9,
            UpdatedAt: "2026-12-26T03:00:00Z");

        string ovJson = JsonSerializer.Serialize(overrides);
        ChannelRoleOverridesResponse? decodedOv = JsonSerializer.Deserialize<ChannelRoleOverridesResponse>(ovJson, JsonOptions);
        Assert.NotNull(decodedOv);
        Assert.False(decodedOv!.InheritParent);
        Assert.Equal("ops", decodedOv.ChannelId);
        Assert.Single(decodedOv.Overrides);
        Assert.Single(decodedOv.InheritedOverrides);
        Assert.Equal("root", decodedOv.InheritedOverrides[0].SourceChannelId);
    }

    // -----------------------------------------------------------------------
    // 2. Pure IPv4 / IPv6 CIDR Validation
    // -----------------------------------------------------------------------

    [Theory]
    [InlineData("203.0.113.42", CidrAddressFamily.IPv4, "203.0.113.42/32", 32)]
    [InlineData("192.0.2.55/24", CidrAddressFamily.IPv4, "192.0.2.0/24", 24)]
    [InlineData("10.20.30.40/8", CidrAddressFamily.IPv4, "10.0.0.0/8", 8)]
    [InlineData("2001:db8::1", CidrAddressFamily.IPv6, "2001:db8::1/128", 128)]
    [InlineData("2001:db8:0:1::5/48", CidrAddressFamily.IPv6, "2001:db8::/48", 48)]
    [InlineData("::ffff:192.0.2.10/120", CidrAddressFamily.IPv4, "192.0.2.0/24", 24)]
    [InlineData("::ffff:203.0.113.9", CidrAddressFamily.IPv4, "203.0.113.9/32", 32)]
    public void CidrValidator_AcceptsAndCanonicalizesValidAddresses(
        string input,
        CidrAddressFamily expectedFamily,
        string expectedCanonical,
        int expectedBits)
    {
        CidrValidationResult result = MumboCidrValidator.Validate(input);
        Assert.True(result.IsValid, result.Message);
        Assert.NotNull(result.Value);
        Assert.Equal(expectedFamily, result.Value!.Family);
        Assert.Equal(expectedCanonical, result.Value.CanonicalCidr);
        Assert.Equal(expectedBits, result.Value.PrefixLength);
    }

    [Theory]
    [InlineData("", CidrValidationError.Empty)]
    [InlineData("   ", CidrValidationError.Empty)]
    [InlineData("fe80::1%eth0", CidrValidationError.ZoneIdentifierNotAllowed)]
    [InlineData("fe80::/64%en0", CidrValidationError.ZoneIdentifierNotAllowed)]
    [InlineData("010.0.0.1", CidrValidationError.MalformedAddress)]
    [InlineData("10.1", CidrValidationError.MalformedAddress)]
    [InlineData("256.0.0.1", CidrValidationError.MalformedAddress)]
    [InlineData(":::", CidrValidationError.MalformedAddress)]
    [InlineData("2001:db8:::1", CidrValidationError.MalformedAddress)]
    [InlineData("gggg::1", CidrValidationError.MalformedAddress)]
    [InlineData("[2001:db8::1]", CidrValidationError.MalformedAddress)]
    [InlineData("192.0.2.0/33", CidrValidationError.InvalidPrefixLength)]
    [InlineData("2001:db8::/129", CidrValidationError.InvalidPrefixLength)]
    [InlineData("192.0.2.0/-1", CidrValidationError.InvalidPrefixLength)]
    [InlineData("192.0.2.0/08", CidrValidationError.InvalidPrefixLength)]
    [InlineData("0.0.0.0/0", CidrValidationError.WildcardPrefixNotAllowed)]
    [InlineData("::/0", CidrValidationError.WildcardPrefixNotAllowed)]
    [InlineData("::ffff:192.0.2.0/96", CidrValidationError.WildcardPrefixNotAllowed)]
    [InlineData("::ffff:192.0.2.0/80", CidrValidationError.Ipv4MappedPrefixTooShort)]
    public void CidrValidator_RejectsMalformedOrDisallowedPrefixes(string input, CidrValidationError expectedError)
    {
        CidrValidationResult result = MumboCidrValidator.Validate(input);
        Assert.False(result.IsValid);
        Assert.Equal(expectedError, result.Error);
        Assert.Null(result.Value);
    }

    [Fact]
    public void CidrValidator_AllowsWildcardOnlyWhenExplicitlyRequested()
    {
        Assert.True(MumboCidrValidator.Validate("0.0.0.0/0", allowWildcard: true).IsValid);
        Assert.True(MumboCidrValidator.Validate("::/0", allowWildcard: true).IsValid);
    }

    // -----------------------------------------------------------------------
    // 3. Roles, Capabilities & Channel ACL Draft Isolation
    // -----------------------------------------------------------------------

    [Fact]
    public void AdminRoleExtensions_EnforceLeastPrivilegeCapabilities()
    {
        Assert.False(AdminRole.Viewer.CanModerate());
        Assert.False(AdminRole.Viewer.CanManageIpBans());
        Assert.True(AdminRole.Moderator.CanModerate());
        Assert.False(AdminRole.Moderator.CanManageIpBans());
        Assert.False(AdminRole.Moderator.CanManageRegisteredUsers());
        Assert.False(AdminRole.Moderator.CanManageChannelAcl());
        Assert.True(AdminRole.Admin.CanModerate());
        Assert.True(AdminRole.Admin.CanManageIpBans());
        Assert.True(AdminRole.Admin.CanManageRegisteredUsers());
        Assert.True(AdminRole.Admin.CanManageRoles());
        Assert.True(AdminRole.Admin.CanManageChannelAcl());
    }

    [Fact]
    public void RbacPermissionHelper_ResolvesRankAndDenyPrecedence()
    {
        var member = new RbacRole("member", "Member", 10, true, 1, "t", "t", Allow: [AclPermissionNames.Speak, AclPermissionNames.Enter]);
        var muted = new RbacRole("muted", "Muted", 20, false, 1, "t", "t", Deny: [AclPermissionNames.Speak]);
        var tie = new RbacRole("speaker", "Speaker", 20, false, 1, "t", "t", Allow: [AclPermissionNames.Speak]);

        IReadOnlyList<RbacRole> sorted = RbacPermissionHelper.SortByRankDescending([member, muted]);
        Assert.Equal("muted", sorted[0].Id);

        IReadOnlyDictionary<string, bool> eff = RbacPermissionHelper.ComputeEffectivePermissions([member, muted, tie]);
        Assert.True(eff[AclPermissionNames.Enter]);
        Assert.False(eff[AclPermissionNames.Speak]); // Deny wins over Allow at equal rank 20, overriding rank 10 Allow.

        Assert.True(RbacPermissionHelper.IsValidRoleId("dj_team-1"));
        Assert.False(RbacPermissionHelper.IsValidRoleId("../admin"));
        Assert.False(RbacPermissionHelper.IsValidRoleId("Upper Case"));
    }

    [Fact]
    public void ChannelRoleOverrideDraft_IsolatesEditsAndDiscardsCleanly()
    {
        var snapshot = new ChannelRoleOverridesResponse(
            ChannelId: "lobby",
            InheritParent: true,
            Overrides: [new ChannelRoleOverride("member", true, [AclPermissionNames.Speak], null)],
            InheritedOverrides: [],
            Version: 4,
            UpdatedAt: "2026-12-26T00:00:00Z");

        var draft = new ChannelRoleOverrideDraft(snapshot);
        Assert.False(draft.IsDirty);

        draft.InheritParent = false;
        Assert.True(draft.IsDirty);
        Assert.True(draft.AddRoleOverride("guest"));
        Assert.False(draft.AddRoleOverride("guest")); // duplicate rejected
        draft.Entries[1].SetState(AclPermissionNames.Move, AclPermissionTriState.Deny);

        PutChannelRoleOverridesRequest putReq = draft.ToPutRequest();
        Assert.False(putReq.InheritParent);
        Assert.Equal(4, putReq.Version);
        Assert.Equal(2, putReq.Overrides.Count);
        Assert.NotNull(putReq.Overrides[1].Deny);
        Assert.Equal(new[] { AclPermissionNames.Move }, putReq.Overrides[1].Deny!);

        draft.DiscardChanges();
        Assert.False(draft.IsDirty);
        Assert.True(draft.InheritParent);
        Assert.Single(draft.Entries);
    }

    // -----------------------------------------------------------------------
    // 4. Token Redaction & Error Formatting
    // -----------------------------------------------------------------------

    [Fact]
    public void ModerationErrorFormatter_RedactsExplicitAndGenericBearerTokens()
    {
        string raw = $"Rejected Bearer {FakeAdminToken} and secondary Bearer another.secret.jwt with {{\"token\":\"{FakeJoinJwt}\"}}";
        string redacted = ModerationErrorFormatter.RedactTokens(raw, FakeAdminToken, FakeJoinJwt);
        Assert.DoesNotContain(FakeAdminToken, redacted, StringComparison.Ordinal);
        Assert.DoesNotContain("another.secret.jwt", redacted, StringComparison.Ordinal);
        Assert.DoesNotContain(FakeJoinJwt, redacted, StringComparison.Ordinal);
        Assert.Contains("[REDACTED]", redacted, StringComparison.Ordinal);

        var conflictEx = new MumboApiException(HttpStatusCode.Conflict, "version_conflict", $"stale for {FakeAdminToken}");
        Assert.True(conflictEx.IsVersionConflict);
        string formatted = ModerationErrorFormatter.FormatError(conflictEx, FakeAdminToken);
        Assert.Contains("409", formatted, StringComparison.Ordinal);
        Assert.DoesNotContain(FakeAdminToken, formatted, StringComparison.Ordinal);
    }

    // -----------------------------------------------------------------------
    // 5. Admin Token Isolation, Routes, Methods & Redacted API Errors
    // -----------------------------------------------------------------------

    [Theory]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData("Bearer   ")]
    [InlineData("bad\r\ntoken")]
    public async Task ModerationEndpoints_RejectMissingOrMalformedAdminTokenWithoutHttpCall(string badToken)
    {
        int calls = 0;
        using var handler = new StubHandler((_, _) =>
        {
            calls++;
            return Task.FromResult(JsonResponse(HttpStatusCode.OK, "{}"));
        });
        var client = new MumboApiClient(ServerBaseUrl, new HttpClient(handler));

        await Assert.ThrowsAsync<MumboApiException>(() => client.AdminListBansAsync(badToken));
        await Assert.ThrowsAsync<MumboApiException>(() => client.AdminListUsersAsync(badToken));
        await Assert.ThrowsAsync<MumboApiException>(() => client.AdminListRolesAsync(badToken));
        await Assert.ThrowsAsync<MumboApiException>(() => client.AdminGetChannelRoleOverridesAsync("lobby", badToken));
        await Assert.ThrowsAsync<MumboApiException>(() => client.AdminKickParticipantAsync("mumbo-lobby", "alice", null, badToken));
        await Assert.ThrowsAsync<MumboApiException>(() => client.AdminMuteParticipantAsync("mumbo-lobby", "alice", true, null, badToken));
        await Assert.ThrowsAsync<MumboApiException>(() => client.AdminDeafenParticipantAsync("mumbo-lobby", "alice", true, null, badToken));
        Assert.Equal(0, calls);
    }

    [Fact]
    public async Task ModerationEndpoints_RejectPathTraversalSegmentsBeforeHttpCall()
    {
        int calls = 0;
        using var handler = new StubHandler((_, _) =>
        {
            calls++;
            return Task.FromResult(JsonResponse(HttpStatusCode.OK, "{}"));
        });
        var client = new MumboApiClient(ServerBaseUrl, new HttpClient(handler));

        await Assert.ThrowsAsync<ArgumentException>(() => client.AdminDeleteBanAsync("../root", FakeAdminToken));
        await Assert.ThrowsAsync<ArgumentException>(() => client.AdminDeleteUserAsync("a/b", FakeAdminToken));
        await Assert.ThrowsAsync<ArgumentException>(() => client.AdminDeleteRoleAsync("..", FakeAdminToken));
        await Assert.ThrowsAsync<ArgumentException>(() => client.AdminGetChannelRoleOverridesAsync("root\\sub", FakeAdminToken));
        Assert.Equal(0, calls);
    }

    [Fact]
    public async Task ModerationEndpoints_SendExactRoutesMethodsHeadersAndIfMatch()
    {
        var recorded = new List<(HttpMethod Method, string PathAndQuery, string? Auth, string? IfMatch, string? Csrf, bool NoStore)>();
        using var handler = new StubHandler((req, _) =>
        {
            recorded.Add((
                req.Method,
                req.RequestUri!.PathAndQuery,
                req.Headers.Authorization?.Parameter,
                req.Headers.TryGetValues("If-Match", out IEnumerable<string>? im) ? string.Join(",", im) : null,
                req.Headers.TryGetValues("X-CSRF-Token", out IEnumerable<string>? cs) ? string.Join(",", cs) : null,
                req.Headers.CacheControl?.NoStore == true));

            string path = req.RequestUri.AbsolutePath;
            object body = path switch
            {
                "/api/v1/admin/auth/login" or "/api/v1/admin/auth/me" =>
                    new AdminSessionResponse("ops", "admin", "bearer", FakeCsrfToken),
                "/api/v1/admin/auth/logout" => new object(),
                "/api/v1/admin/rooms" => new AdminRoomsResponse([]),
                "/api/v1/admin/rooms/mumbo-lobby/participants" =>
                    new AdminRoomParticipantsResponse("mumbo-lobby", []),
                _ when path.EndsWith("/kick", StringComparison.Ordinal) =>
                    new AdminModerationResponse("mumbo-lobby", "alice", "kick", true),
                _ when path.EndsWith("/mute", StringComparison.Ordinal) =>
                    new AdminModerationResponse("mumbo-lobby", "alice", "mute", true, Muted: true),
                _ when path.EndsWith("/deafen", StringComparison.Ordinal) =>
                    new AdminModerationResponse("mumbo-lobby", "alice", "deafen", true, Deafened: true),
                "/api/v1/admin/bans" when req.Method == HttpMethod.Get => new AdminBanListResponse([]),
                "/api/v1/admin/bans" or "/api/v1/admin/bans/ban_1" when req.Method != HttpMethod.Delete =>
                    new AdminBan("ban_1", "r", 2, "t", "t", Identity: "alice"),
                "/api/v1/admin/users" when req.Method == HttpMethod.Get => new RegisteredUserListResponse([], 0),
                "/api/v1/admin/users" =>
                    new RegisteredUser("usr_1", "alice", "Alice", ["member"], "active", 1, "t", "t"),
                "/api/v1/admin/users/usr_1" when req.Method == HttpMethod.Patch =>
                    new RegisteredUserMutationResponse("usr_1", "alice", "Alice", ["member"], "active", 2, "t", "t"),
                "/api/v1/admin/users/usr_1" when req.Method == HttpMethod.Delete =>
                    new DeleteRegisteredUserResponse(true, "usr_1", "alice"),
                "/api/v1/admin/roles" when req.Method == HttpMethod.Get => new RbacRoleListResponse([]),
                "/api/v1/admin/roles" => new RbacRole("dj", "DJ", 15, false, 1, "t", "t"),
                "/api/v1/admin/roles/dj" when req.Method == HttpMethod.Patch =>
                    new RbacRoleMutationResponse("dj", "DJ", 16, false, 2, "t", "t"),
                "/api/v1/admin/roles/dj" when req.Method == HttpMethod.Delete =>
                    new DeleteRbacRoleResponse(true, "dj"),
                "/api/v1/admin/channels/lobby/role-overrides" when req.Method == HttpMethod.Get =>
                    new ChannelRoleOverridesResponse("lobby", true, [], [], 3, "t"),
                "/api/v1/admin/channels/lobby/role-overrides" when req.Method == HttpMethod.Put =>
                    new PutChannelRoleOverridesResponse("lobby", false, [], [], 4, "t"),
                _ => new object(),
            };
            HttpStatusCode status = req.Method == HttpMethod.Delete && path == "/api/v1/admin/bans/ban_1"
                ? HttpStatusCode.NoContent
                : HttpStatusCode.OK;
            return Task.FromResult(status == HttpStatusCode.NoContent
                ? new HttpResponseMessage(HttpStatusCode.NoContent)
                : JsonResponse(status, JsonSerializer.Serialize(body)));
        });

        var client = new MumboApiClient(ServerBaseUrl, new HttpClient(handler));

        await client.AdminLoginAsync(FakeAdminToken);
        await client.AdminGetSessionMeAsync(FakeAdminToken);
        await client.AdminLogoutAsync(FakeAdminToken, FakeCsrfToken);
        await client.AdminListRoomsAsync(FakeAdminToken);
        await client.AdminListRoomParticipantsAsync("mumbo-lobby", FakeAdminToken);
        await client.AdminKickParticipantAsync("mumbo-lobby", "alice", "rule", FakeAdminToken, FakeCsrfToken);
        await client.AdminMuteParticipantAsync("mumbo-lobby", "alice", true, "noise", FakeAdminToken, FakeCsrfToken);
        await client.AdminDeafenParticipantAsync("mumbo-lobby", "alice", true, "break", FakeAdminToken, FakeCsrfToken);
        await client.AdminListBansAsync(FakeAdminToken, includeExpired: true);
        await client.AdminCreateBanAsync(new AdminCreateBanRequest(Identity: "alice", Reason: "r"), FakeAdminToken, FakeCsrfToken);
        await client.AdminUpdateBanAsync("ban_1", new AdminUpdateBanRequest(Reason: "r2", Version: 1), FakeAdminToken, 1, FakeCsrfToken);
        await client.AdminDeleteBanAsync("ban_1", FakeAdminToken, 2, FakeCsrfToken);
        await client.AdminListUsersAsync(FakeAdminToken, query: "ali", role: "member", status: "active", limit: 50, offset: 10);
        await client.AdminCreateUserAsync(new CreateRegisteredUserRequest("alice"), FakeAdminToken, FakeCsrfToken);
        await client.AdminUpdateUserAsync("usr_1", new UpdateRegisteredUserRequest(DisplayName: "Alice"), FakeAdminToken, 1, FakeCsrfToken);
        await client.AdminDeleteUserAsync("usr_1", FakeAdminToken, 2, FakeCsrfToken);
        await client.AdminListRolesAsync(FakeAdminToken);
        await client.AdminCreateRoleAsync(new CreateRbacRoleRequest("dj", "DJ", 15), FakeAdminToken, FakeCsrfToken);
        await client.AdminUpdateRoleAsync("dj", new UpdateRbacRoleRequest(Rank: 16), FakeAdminToken, 1, FakeCsrfToken);
        await client.AdminDeleteRoleAsync("dj", FakeAdminToken, 2, FakeCsrfToken);
        await client.AdminGetChannelRoleOverridesAsync("lobby", FakeAdminToken);
        await client.AdminPutChannelRoleOverridesAsync("lobby", new PutChannelRoleOverridesRequest([], InheritParent: false, Version: 3), FakeAdminToken, 3, FakeCsrfToken);

        Assert.Equal(22, recorded.Count);
        Assert.Equal(HttpMethod.Post, recorded[0].Method);
        Assert.Equal("/api/v1/admin/auth/login", recorded[0].PathAndQuery);
        Assert.Equal(HttpMethod.Get, recorded[8].Method);
        Assert.Equal("/api/v1/admin/bans?include_expired=true", recorded[8].PathAndQuery);
        Assert.Equal(HttpMethod.Patch, recorded[10].Method);
        Assert.Equal("/api/v1/admin/bans/ban_1", recorded[10].PathAndQuery);
        Assert.Equal("\"1\"", recorded[10].IfMatch);
        Assert.Equal(HttpMethod.Delete, recorded[11].Method);
        Assert.Equal("/api/v1/admin/bans/ban_1", recorded[11].PathAndQuery);
        Assert.Equal("\"2\"", recorded[11].IfMatch);
        Assert.Equal("/api/v1/admin/users?limit=50&offset=10&q=ali&role=member&status=active", recorded[12].PathAndQuery);
        Assert.Equal(HttpMethod.Put, recorded[21].Method);
        Assert.Equal("/api/v1/admin/channels/lobby/role-overrides", recorded[21].PathAndQuery);
        Assert.Equal("\"3\"", recorded[21].IfMatch);

        // Every authenticated call (skip login which puts token in POST body) sends header-only Bearer + Cache-Control: no-store
        for (int i = 1; i < recorded.Count; i++)
        {
            Assert.Equal(FakeAdminToken, recorded[i].Auth);
            Assert.True(recorded[i].NoStore);
        }
    }

    [Fact]
    public async Task ModerationEndpoints_RedactAdminAndCsrfTokensFromErrors()
    {
        using var handler = new StubHandler((_, _) =>
        {
            string payload = JsonSerializer.Serialize(new
            {
                error = new
                {
                    code = "version_conflict",
                    message = $"Conflict for Bearer {FakeAdminToken} csrf={FakeCsrfToken}",
                },
            });
            return Task.FromResult(JsonResponse(HttpStatusCode.Conflict, payload));
        });

        var client = new MumboApiClient(ServerBaseUrl, new HttpClient(handler));
        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.AdminUpdateBanAsync("ban_1", new AdminUpdateBanRequest(Reason: "x"), FakeAdminToken, 1, FakeCsrfToken));

        Assert.True(ex.IsVersionConflict);
        Assert.DoesNotContain(FakeAdminToken, ex.Message, StringComparison.Ordinal);
        Assert.DoesNotContain(FakeCsrfToken, ex.Message, StringComparison.Ordinal);
        Assert.Contains("[REDACTED]", ex.Message, StringComparison.Ordinal);
    }

    private static HttpResponseMessage JsonResponse(HttpStatusCode status, string json) =>
        new(status)
        {
            Content = new StringContent(json, Encoding.UTF8, "application/json"),
        };

    private sealed class StubHandler(
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> responder) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(HttpRequestMessage request, CancellationToken cancellationToken) =>
            responder(request, cancellationToken);
    }
}
