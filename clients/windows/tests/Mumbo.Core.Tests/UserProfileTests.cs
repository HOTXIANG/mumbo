using System.Net;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class UserProfileTests
{
    private const string ServerUrl = "https://voice.example.test";
    private const string JoinToken = "test-join-jwt-secret-98765";
    private const string AdminToken = "test-admin-bearer-secret-43210";

    private sealed class StubHttpMessageHandler(
        Func<HttpRequestMessage, CancellationToken, Task<HttpResponseMessage>> handler) : HttpMessageHandler
    {
        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            handler(request, cancellationToken);
    }

    private static HttpResponseMessage JsonResponse(HttpStatusCode status, string json) =>
        new(status)
        {
            Content = new StringContent(json, Encoding.UTF8, "application/json"),
        };

    // =========================================================================
    // DTO Serialization Tests
    // =========================================================================

    [Fact]
    public void UserProfile_RoundTripsSnakeCaseJson()
    {
        string raw = """
            {
              "user_id": "maya_chen",
              "display_name": "Maya Chen",
              "bio": "Hello **world** https://example.test",
              "has_avatar": true,
              "avatar_etag": "\"abc123\"",
              "avatar_mime_type": "image/jpeg",
              "avatar_size_bytes": 12345,
              "updated_at": "2026-12-26T00:00:00Z"
            }
            """;

        UserProfile? profile = JsonSerializer.Deserialize<UserProfile>(raw);
        Assert.NotNull(profile);
        Assert.Equal("maya_chen", profile.UserId);
        Assert.Equal("Maya Chen", profile.DisplayName);
        Assert.Equal("Hello **world** https://example.test", profile.Bio);
        Assert.True(profile.HasAvatar);
        Assert.Equal("\"abc123\"", profile.AvatarETag);
        Assert.Equal("image/jpeg", profile.AvatarMimeType);
        Assert.Equal(12345L, profile.AvatarSizeBytes);
        Assert.Equal("2026-12-26T00:00:00Z", profile.UpdatedAt);

        string serialized = JsonSerializer.Serialize(profile);
        Assert.Contains("\"user_id\":\"maya_chen\"", serialized, StringComparison.Ordinal);
        UserProfile? roundTripped = JsonSerializer.Deserialize<UserProfile>(serialized);
        Assert.NotNull(roundTripped);
        Assert.Equal("\"abc123\"", roundTripped.AvatarETag);
    }

    [Fact]
    public void UpdateUserProfileRequest_OmitsNullFields()
    {
        string bioOnly = JsonSerializer.Serialize(new UpdateUserProfileRequest(Bio: "new bio"));
        Assert.Contains("\"bio\":\"new bio\"", bioOnly, StringComparison.Ordinal);
        Assert.DoesNotContain("display_name", bioOnly, StringComparison.Ordinal);

        string nameOnly = JsonSerializer.Serialize(new UpdateUserProfileRequest(DisplayName: "Alex"));
        Assert.Contains("\"display_name\":\"Alex\"", nameOnly, StringComparison.Ordinal);
        Assert.DoesNotContain("\"bio\"", nameOnly, StringComparison.Ordinal);
    }

    [Fact]
    public void AvatarUploadAndAdminResetResponses_DeserializeCorrectly()
    {
        string uploadJson = """
            {
              "user_id": "alex",
              "content_type": "image/png",
              "etag": "\"sha256hex\"",
              "size_bytes": 4096,
              "updated_at": "2026-12-26T01:00:00Z"
            }
            """;
        AvatarUploadResponse? upload = JsonSerializer.Deserialize<AvatarUploadResponse>(uploadJson);
        Assert.NotNull(upload);
        Assert.Equal("alex", upload.UserId);
        Assert.Equal("image/png", upload.ContentType);
        Assert.Equal("\"sha256hex\"", upload.ETag);
        Assert.Equal(4096L, upload.SizeBytes);

        string resetJson = """
            {
              "user_id": "alex",
              "had_bio": true,
              "profile": {
                "user_id": "alex",
                "display_name": "Alex",
                "bio": "",
                "has_avatar": false
              }
            }
            """;
        AdminResetUserBioResponse? reset = JsonSerializer.Deserialize<AdminResetUserBioResponse>(resetJson);
        Assert.NotNull(reset);
        Assert.Equal("alex", reset.UserId);
        Assert.True(reset.HadBio);
        Assert.Equal(string.Empty, reset.Profile.Bio);
    }

    // =========================================================================
    // Validation & Formatting Helpers
    // =========================================================================

    [Theory]
    [InlineData(null)]
    [InlineData("")]
    [InlineData("   ")]
    [InlineData(".")]
    [InlineData("..")]
    [InlineData("user/name")]
    [InlineData("user\\name")]
    [InlineData("user\nname")]
    public void ValidateUserId_RejectsInvalidIds(string? raw)
    {
        UserProfileValidationResult result = UserProfileValidation.ValidateUserId(raw);
        Assert.False(result.IsValid);
        Assert.Equal(UserProfileValidationError.InvalidUserId, result.Error);
    }

    [Fact]
    public void ValidateUserId_RejectsOver128Characters()
    {
        string tooLong = new('a', UserProfileLimits.MaxUserIdLength + 1);
        Assert.False(UserProfileValidation.ValidateUserId(tooLong).IsValid);

        string exact = new('a', UserProfileLimits.MaxUserIdLength);
        Assert.True(UserProfileValidation.ValidateUserId(exact).IsValid);
    }

    [Fact]
    public void ValidateDisplayName_SanitizesControlsAndBlocksHtmlOrScripts()
    {
        UserProfileValidationResult ok = UserProfileValidation.ValidateDisplayName("  Maya\u0000 Chen\t ");
        Assert.True(ok.IsValid);
        Assert.Equal("Maya Chen", ok.NormalizedValue);

        Assert.Equal(
            UserProfileValidationError.DisallowedRawHtml,
            UserProfileValidation.ValidateDisplayName("<script>alert(1)</script>").Error);
        Assert.Equal(
            UserProfileValidationError.DisallowedUriScheme,
            UserProfileValidation.ValidateDisplayName("javascript:alert(1)").Error);
        Assert.Equal(
            UserProfileValidationError.DisplayNameTooLong,
            UserProfileValidation.ValidateDisplayName(new string('x', UserProfileLimits.MaxDisplayNameLength + 1)).Error);
    }

    [Fact]
    public void ValidateBio_EnforcesUtf8ByteLimitAndNormalizesLineEndings()
    {
        UserProfileValidationResult normalized = UserProfileValidation.ValidateBio("line1\r\nline2\rline3");
        Assert.True(normalized.IsValid);
        Assert.Equal("line1\nline2\nline3", normalized.NormalizedValue);

        // Each CJK char is 3 bytes in UTF-8: 683 * 3 = 2049 > 2048.
        string overBytes = new('汉', 683);
        Assert.Equal(2049, UserProfileValidation.GetBioUtf8ByteCount(overBytes));
        UserProfileValidationResult tooLarge = UserProfileValidation.ValidateBio(overBytes);
        Assert.False(tooLarge.IsValid);
        Assert.Equal(UserProfileValidationError.BioTooLarge, tooLarge.Error);

        // 682 * 3 = 2046 <= 2048.
        string withinBytes = new('汉', 682);
        Assert.True(UserProfileValidation.ValidateBio(withinBytes).IsValid);

        Assert.Equal(
            UserProfileValidationError.DisallowedRawHtml,
            UserProfileValidation.ValidateBio("hello <img src=x>").Error);
        Assert.Equal(
            UserProfileValidationError.DisallowedUriScheme,
            UserProfileValidation.ValidateBio("click data:text/html,hi").Error);
    }

    [Fact]
    public void ValidateAvatarUpload_ChecksSizeMimeAndHeaderInjection()
    {
        Assert.Equal(
            UserProfileValidationError.InvalidAvatarData,
            UserProfileValidation.ValidateAvatarUpload([], "image/png").Error);

        byte[] oversized = new byte[UserProfileLimits.DefaultMaxAvatarBytes + 1];
        Assert.Equal(
            UserProfileValidationError.AvatarTooLarge,
            UserProfileValidation.ValidateAvatarUpload(oversized, "image/jpeg").Error);

        Assert.Equal(
            UserProfileValidationError.UnsupportedAvatarMimeType,
            UserProfileValidation.ValidateAvatarUpload([1, 2, 3], "image/svg+xml").Error);

        Assert.Equal(
            UserProfileValidationError.UnsupportedAvatarMimeType,
            UserProfileValidation.ValidateAvatarUpload([1, 2, 3], "image/png\r\nX-Inject: 1").Error);

        UserProfileValidationResult valid = UserProfileValidation.ValidateAvatarUpload([0xFF, 0xD8, 0xFF], "IMAGE/JPEG; charset=utf-8");
        Assert.True(valid.IsValid);
        Assert.Equal("image/jpeg", valid.NormalizedValue);
    }

    [Fact]
    public void BuildAvatarCacheKey_IsLengthPrefixedSha256AndLeaksNoRawIdentifiers()
    {
        string key1 = UserProfileValidation.BuildAvatarCacheKey("https://voice.example.test", "ab", "cd", "etag1");
        string key2 = UserProfileValidation.BuildAvatarCacheKey("https://voice.example.test", "a", "b|cd", "etag1");
        string key3 = UserProfileValidation.BuildAvatarCacheKey("https://voice.example.test", "ab", "cd", "\"etag1\"");

        Assert.Equal(64, key1.Length);
        Assert.NotEqual(key1, key2);
        Assert.Equal(key1, key3); // Quotes normalized to strong ETag
        Assert.DoesNotContain("voice.example.test", key1, StringComparison.Ordinal);
        Assert.DoesNotContain("ab", key1, StringComparison.Ordinal);
        Assert.DoesNotContain("cd", key1, StringComparison.Ordinal);
    }

    [Fact]
    public void GetInitials_AndFormatStrongETag_AndSplitBioSegments_BehaveProperly()
    {
        Assert.Equal("MC", UserProfileValidation.GetInitials("Maya Chen", "maya"));
        Assert.Equal("A", UserProfileValidation.GetInitials("alex", "alex_id"));
        Assert.Equal("AR", UserProfileValidation.GetInitials("", "alex_rivera"));
        Assert.Equal("?", UserProfileValidation.GetInitials("", ""));

        Assert.Equal("\"abc\"", UserProfileValidation.FormatStrongETag("abc"));
        Assert.Equal("\"abc\"", UserProfileValidation.FormatStrongETag("W/\"abc\""));
        Assert.Null(UserProfileValidation.FormatStrongETag("   "));

        var segments = UserProfileValidation.SplitBioSegments("Visit https://mumbo.example.test/docs and mailto:team@mumbo.example.test.");
        Assert.Equal(5, segments.Count);
        Assert.Equal("https://mumbo.example.test/docs", segments[1].SafeLink?.ToString());
        Assert.Equal("mailto:team@mumbo.example.test", segments[3].SafeLink?.ToString());
        Assert.Equal(".", segments[4].Text);
        Assert.Null(segments[4].SafeLink);
    }

    [Fact]
    public void RedactSecrets_ReplacesTokensWithRedactedPlaceholder()
    {
        string raw = $"Error 401 for Bearer {AdminToken} and {JoinToken}";
        string redacted = UserProfileValidation.RedactSecrets(raw, $"Bearer {AdminToken}", JoinToken);
        Assert.DoesNotContain(AdminToken, redacted, StringComparison.Ordinal);
        Assert.DoesNotContain(JoinToken, redacted, StringComparison.Ordinal);
        Assert.Contains("[redacted]", redacted, StringComparison.Ordinal);
    }

    // =========================================================================
    // MumboApiClient HTTP Route & Header Tests
    // =========================================================================

    [Fact]
    public async Task ApiClient_ProfileCrudAndAvatarAndAdminReset_UseExactRoutesAndHeaders()
    {
        var seenRequests = new List<(HttpMethod Method, string Path, string? Auth, string? ContentType, string? Body)>();
        var handler = new StubHttpMessageHandler(async (req, ct) =>
        {
            string? body = req.Content is not null ? await req.Content.ReadAsStringAsync(ct) : null;
            seenRequests.Add((
                req.Method,
                req.RequestUri!.PathAndQuery,
                req.Headers.Authorization?.ToString(),
                req.Content?.Headers.ContentType?.MediaType,
                body));

            if (req.Method == HttpMethod.Get && req.RequestUri.AbsolutePath == "/api/v1/users/maya%20chen/profile")
            {
                return JsonResponse(HttpStatusCode.OK, """{"user_id":"maya chen","display_name":"Maya","bio":"Hi","has_avatar":false}""");
            }

            if (req.Method == HttpMethod.Patch && req.RequestUri.AbsolutePath == "/api/v1/users/maya%20chen/profile")
            {
                return JsonResponse(HttpStatusCode.OK, """{"user_id":"maya chen","display_name":"Maya C","bio":"Updated","has_avatar":false}""");
            }

            if (req.Method == HttpMethod.Put && req.RequestUri.AbsolutePath == "/api/v1/users/maya%20chen/avatar")
            {
                return JsonResponse(HttpStatusCode.OK, """{"user_id":"maya chen","content_type":"image/jpeg","etag":"\"e1\"","size_bytes":3,"updated_at":"2026-12-26T00:00:00Z"}""");
            }

            if (req.Method == HttpMethod.Delete && req.RequestUri.AbsolutePath == "/api/v1/users/maya%20chen/avatar")
            {
                return new HttpResponseMessage(HttpStatusCode.NoContent);
            }

            if (req.Method == HttpMethod.Delete && req.RequestUri.AbsolutePath == "/api/v1/admin/users/alex/bio")
            {
                return JsonResponse(HttpStatusCode.OK, """{"user_id":"alex","had_bio":true,"profile":{"user_id":"alex","display_name":"Alex","bio":"","has_avatar":false}}""");
            }

            return JsonResponse(HttpStatusCode.NotFound, """{"error":{"code":"not_found","message":"missing"}}""");
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient(ServerUrl, http);

        UserProfile got = await client.GetUserProfileAsync("maya chen", JoinToken);
        Assert.Equal("Maya", got.DisplayName);

        UserProfile patched = await client.UpdateUserProfileAsync(
            "maya chen",
            new UpdateUserProfileRequest(DisplayName: "Maya C", Bio: "Updated"),
            JoinToken);
        Assert.Equal("Updated", patched.Bio);

        AvatarUploadResponse uploaded = await client.UploadUserAvatarAsync(
            "maya chen",
            [0xFF, 0xD8, 0xFF],
            "image/jpeg",
            JoinToken);
        Assert.Equal("\"e1\"", uploaded.ETag);

        await client.DeleteUserAvatarAsync("maya chen", JoinToken);

        AdminResetUserBioResponse reset = await client.AdminResetUserBioAsync(
            "alex",
            "policy violation",
            AdminToken);
        Assert.True(reset.HadBio);

        Assert.Equal(5, seenRequests.Count);
        Assert.Equal($"Bearer {JoinToken}", seenRequests[0].Auth);
        Assert.Equal(HttpMethod.Patch, seenRequests[1].Method);
        Assert.Contains("\"display_name\":\"Maya C\"", seenRequests[1].Body, StringComparison.Ordinal);
        Assert.Equal(HttpMethod.Put, seenRequests[2].Method);
        Assert.Equal("image/jpeg", seenRequests[2].ContentType);
        Assert.Equal(HttpMethod.Delete, seenRequests[3].Method);
        Assert.Equal(HttpMethod.Delete, seenRequests[4].Method);
        Assert.Equal("/api/v1/admin/users/alex/bio", seenRequests[4].Path);
        Assert.Equal($"Bearer {AdminToken}", seenRequests[4].Auth);
        Assert.Contains("\"reason\":\"policy violation\"", seenRequests[4].Body, StringComparison.Ordinal);
    }

    [Fact]
    public async Task ApiClient_AdminResetUserBio_RedactsBearerTokenInError()
    {
        var handler = new StubHttpMessageHandler((_, _) =>
            Task.FromResult(JsonResponse(
                HttpStatusCode.Forbidden,
                JsonSerializer.Serialize(new
                {
                    error = new
                    {
                        code = "forbidden",
                        message = $"bad token {AdminToken}",
                    },
                }))));

        using var http = new HttpClient(handler);
        var client = new MumboApiClient(ServerUrl, http);

        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.AdminResetUserBioAsync("alex", "spam", AdminToken));
        Assert.Equal(HttpStatusCode.Forbidden, ex.StatusCode);
        Assert.DoesNotContain(AdminToken, ex.Message, StringComparison.Ordinal);
    }

    // =========================================================================
    // MumboSessionStore Caching, Updates & Scope Isolation Tests
    // =========================================================================

    [Fact]
    public async Task SessionStore_ProfileAndAvatarLifecycle_CachesAndClearsOnDisconnect()
    {
        string currentBio = "Initial";
        bool hasAvatar = false;
        var handler = new StubHttpMessageHandler((req, _) =>
        {
            string path = req.RequestUri!.AbsolutePath;
            if (req.Method == HttpMethod.Get && path == "/healthz")
            {
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, """{"status":"ok"}"""));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/server")
            {
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, """{"name":"Test","version":"1.0","protocol_version":"1","livekit_url":"wss://lk.example.test","root_channel_id":"ch1","channel_count":1}"""));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/channels")
            {
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, """{"channels":[{"id":"ch1","parent_id":null,"name":"General","description":"","position":0,"max_users":0,"room_name":"room-1","created_at":"2026-01-01T00:00:00Z"}]}"""));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/presence")
            {
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, """{"participants":[]}"""));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/channels/ch1/token")
            {
                return Task.FromResult(JsonResponse(
                    HttpStatusCode.OK,
                    JsonSerializer.Serialize(new
                    {
                        url = "wss://lk.example.test",
                        token = JoinToken,
                        channel_id = "ch1",
                        room_name = "room-1",
                        identity = "maya",
                        display_name = "Maya",
                        expires_at = "2026-12-27T00:00:00Z",
                    })));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/users/maya/profile")
            {
                return Task.FromResult(JsonResponse(
                    HttpStatusCode.OK,
                    JsonSerializer.Serialize(new UserProfile(
                        UserId: "maya",
                        DisplayName: "Maya",
                        Bio: currentBio,
                        HasAvatar: hasAvatar))));
            }

            if (req.Method == HttpMethod.Patch && path == "/api/v1/users/maya/profile")
            {
                currentBio = "Saved";
                return Task.FromResult(JsonResponse(
                    HttpStatusCode.OK,
                    JsonSerializer.Serialize(new UserProfile(
                        UserId: "maya",
                        DisplayName: "Maya C",
                        Bio: currentBio,
                        HasAvatar: hasAvatar))));
            }

            if (req.Method == HttpMethod.Put && path == "/api/v1/users/maya/avatar")
            {
                hasAvatar = true;
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, """{"user_id":"maya","content_type":"image/jpeg","etag":"\"av1\"","size_bytes":3,"updated_at":"2026-12-26T00:00:00Z"}"""));
            }

            if (req.Method == HttpMethod.Delete && path == "/api/v1/users/maya/avatar")
            {
                hasAvatar = false;
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NoContent));
            }

            if (req.Method == HttpMethod.Delete && path == "/api/v1/admin/users/alex/bio")
            {
                Assert.Equal($"Bearer {AdminToken}", req.Headers.Authorization?.ToString());
                return Task.FromResult(JsonResponse(HttpStatusCode.OK, """{"user_id":"alex","had_bio":true,"profile":{"user_id":"alex","display_name":"Alex","bio":"","has_avatar":false}}"""));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/users/maya/avatar")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.NotFound));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/events")
            {
                return Task.FromResult(new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent(string.Empty, Encoding.UTF8, "text/event-stream"),
                });
            }

            return Task.FromResult(JsonResponse(HttpStatusCode.OK, "{}"));
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        var bookmark = new ServerBookmark("bm1", "Test", ServerUrl, "maya", "Maya");
        using var store = new MumboSessionStore(
            transport,
            bookmarkStore: null,
            clientFactory: url => new MumboApiClient(url, http));

        await store.ConnectAsync(bookmark);
        await store.JoinChannelAsync("ch1");

        UserProfile? fetched = await store.FetchUserProfileAsync("maya");
        Assert.NotNull(fetched);
        Assert.Equal("Initial", fetched.Bio);
        Assert.Equal("Initial", store.GetCachedUserProfile("maya")?.Bio);

        UserProfile updated = await store.UpdateSelfProfileAsync("Maya C", "Saved");
        Assert.Equal("Saved", updated.Bio);
        Assert.Equal("Saved", store.GetCachedUserProfile("maya")?.Bio);

        AvatarUploadResponse upload = await store.UploadSelfAvatarAsync([0xFF, 0xD8, 0xFF], "image/jpeg");
        Assert.Equal("\"av1\"", upload.ETag);
        Assert.True(store.GetCachedUserProfile("maya")?.HasAvatar);

        await store.DeleteSelfAvatarAsync();
        Assert.False(store.GetCachedUserProfile("maya")?.HasAvatar);

        AdminResetUserBioResponse reset = await store.AdminResetUserBioAsync("alex", "cleanup", AdminToken);
        Assert.True(reset.HadBio);
        Assert.Equal(string.Empty, store.GetCachedUserProfile("alex")?.Bio);

        // Missing admin token MUST fail without falling back to join JWT.
        MumboApiException missingToken = await Assert.ThrowsAsync<MumboApiException>(() =>
            store.AdminResetUserBioAsync("alex", "cleanup", "   "));
        Assert.Equal(HttpStatusCode.Unauthorized, missingToken.StatusCode);

        // Disconnect wipes cached profiles.
        await store.DisconnectAsync();
        Assert.Null(store.GetCachedUserProfile("maya"));
        Assert.Null(store.GetCachedUserProfile("alex"));
    }
}
