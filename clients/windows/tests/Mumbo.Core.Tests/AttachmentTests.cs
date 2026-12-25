using System.Net;
using System.Net.Http.Headers;
using System.Text;
using System.Text.Json;
using Mumbo.Core.Models;
using Mumbo.Core.Services;
using Xunit;

namespace Mumbo.Core.Tests;

public sealed class AttachmentTests
{
    private const string ValidAttachmentId1 = "att_0123456789abcdef0123456789abcdef";
    private const string ValidAttachmentId2 = "att_fedcba9876543210fedcba9876543210";
    private const string ValidAttachmentId3 = "att_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";
    private const string TestJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.secret-signature";

    private sealed class StubHandler(Func<HttpRequestMessage, Task<HttpResponseMessage>> handler) : HttpMessageHandler
    {
        public StubHandler(Func<HttpRequestMessage, HttpResponseMessage> syncHandler)
            : this(req => Task.FromResult(syncHandler(req)))
        {
        }

        protected override Task<HttpResponseMessage> SendAsync(
            HttpRequestMessage request,
            CancellationToken cancellationToken) =>
            handler(request);
    }

    private static HttpResponseMessage JsonResp<T>(HttpStatusCode status, T body) =>
        new(status)
        {
            Content = new StringContent(JsonSerializer.Serialize(body), Encoding.UTF8, "application/json"),
        };

    private static HttpResponseMessage ErrorResp(HttpStatusCode status, string code, string message) =>
        JsonResp(status, new ApiErrorEnvelope(new ApiErrorDetail(code, message)));

    private static AttachmentResponse MakeAttachment(string id = ValidAttachmentId1, long sizeBytes = 4096) =>
        new(
            Id: id,
            MimeType: "image/jpeg",
            Width: 1600,
            Height: 1000,
            SizeBytes: sizeBytes,
            Url: $"/api/v1/attachments/{id}?variant=original",
            ThumbUrl: $"/api/v1/attachments/{id}?variant=thumb",
            CreatedAt: "2026-12-25T00:00:00Z",
            ExpiresAt: "2026-12-26T00:00:00Z");

    [Fact]
    public void AttachmentIdValidation_EnforcesStrictFormat()
    {
        Assert.True(AttachmentUploadLimits.IsValidAttachmentId(ValidAttachmentId1));
        Assert.False(AttachmentUploadLimits.IsValidAttachmentId(null));
        Assert.False(AttachmentUploadLimits.IsValidAttachmentId(""));
        Assert.False(AttachmentUploadLimits.IsValidAttachmentId("att_short"));
        Assert.False(AttachmentUploadLimits.IsValidAttachmentId("att_0123456789ABCDEF0123456789abcdef")); // uppercase
        Assert.False(AttachmentUploadLimits.IsValidAttachmentId(ValidAttachmentId1 + "\n")); // trailing newline
        Assert.False(AttachmentUploadLimits.IsValidAttachmentId("msg_0123456789abcdef0123456789abcdef"));
        Assert.False(AttachmentUploadLimits.IsValidAttachmentId("att_0123456789abcdef0123456789abcdeg")); // non-hex
        Assert.False(AttachmentUploadLimits.IsValidAttachmentId("att_0123456789abcdef0123456789abcde")); // 31 hex chars
    }

    [Fact]
    public void MimeAllowlistAndFormatting_RejectsSvgAndHtml()
    {
        Assert.True(AttachmentUploadLimits.IsAllowedMimeType("image/png"));
        Assert.True(AttachmentUploadLimits.IsAllowedMimeType("image/jpeg; charset=binary"));
        Assert.True(AttachmentUploadLimits.IsAllowedMimeType("IMAGE/WEBP"));
        Assert.True(AttachmentUploadLimits.IsAllowedMimeType("image/gif"));
        Assert.False(AttachmentUploadLimits.IsAllowedMimeType("image/svg+xml"));
        Assert.False(AttachmentUploadLimits.IsAllowedMimeType("text/html"));
        Assert.False(AttachmentUploadLimits.IsAllowedMimeType("application/octet-stream"));
        Assert.False(AttachmentUploadLimits.IsAllowedMimeType(null));

        Assert.Equal("512 B", AttachmentUploadLimits.FormatFileSize(512));
        Assert.Equal("1.5 KB", AttachmentUploadLimits.FormatFileSize(1536));
        Assert.Equal("1.4 MB", AttachmentUploadLimits.FormatFileSize((long)(1.4 * 1024 * 1024)));
    }

    [Fact]
    public void DtoSerialization_MatchesOpenApiSnakeCase()
    {
        AttachmentResponse response = MakeAttachment();
        string json = JsonSerializer.Serialize(response);
        Assert.Contains("\"mime_type\":\"image/jpeg\"", json);
        Assert.Contains("\"size_bytes\":4096", json);
        Assert.Contains("\"thumb_url\":", json);
        Assert.Contains("\"created_at\":", json);
        Assert.Contains("\"expires_at\":", json);

        AttachmentResponse? decoded = JsonSerializer.Deserialize<AttachmentResponse>(json);
        Assert.Equal(response, decoded);

        var msgReq = new CreateMessageRequest(
            ClientMsgId: "11111111-1111-1111-1111-111111111111",
            Body: "",
            Format: "plain",
            AttachmentIds: [ValidAttachmentId1]);
        string reqJson = JsonSerializer.Serialize(msgReq);
        Assert.Contains("\"client_msg_id\":", reqJson);
        Assert.Contains("\"attachment_ids\":", reqJson);
        Assert.DoesNotContain("\"reply_to_id\":", reqJson);
    }

    [Fact]
    public async Task UploadAttachmentAsync_SendsMultipartFieldsAndBearerHeader()
    {
        string? capturedAuth = null;
        string? capturedChannelId = null;
        string? capturedRecipient = null;
        string? capturedFileName = null;
        string? capturedFileMime = null;
        byte[]? capturedFileBytes = null;
        byte[] payload = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A];

        using var handler = new StubHandler(async req =>
        {
            Assert.Equal(HttpMethod.Post, req.Method);
            Assert.Equal("/api/v1/attachments", req.RequestUri?.AbsolutePath);
            capturedAuth = req.Headers.Authorization?.ToString();

            Assert.IsType<MultipartFormDataContent>(req.Content);
            var multipart = (MultipartFormDataContent)req.Content!;
            foreach (HttpContent part in multipart)
            {
                string? name = part.Headers.ContentDisposition?.Name?.Trim('"');
                if (name == "channel_id")
                {
                    capturedChannelId = await part.ReadAsStringAsync();
                }
                else if (name == "recipient_identity")
                {
                    capturedRecipient = await part.ReadAsStringAsync();
                }
                else if (name == "file")
                {
                    capturedFileName = part.Headers.ContentDisposition?.FileName?.Trim('"');
                    capturedFileMime = part.Headers.ContentType?.MediaType;
                    capturedFileBytes = await part.ReadAsByteArrayAsync();
                }
            }

            return JsonResp(HttpStatusCode.Created, MakeAttachment());
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        AttachmentResponse result = await client.UploadAttachmentAsync(
            data: payload,
            mimeType: "image/png",
            fileName: "dir/bad\"name.png",
            bearerToken: TestJwt,
            channelId: "chan-1",
            recipientIdentity: "bob");

        Assert.Equal(ValidAttachmentId1, result.Id);
        Assert.Equal($"Bearer {TestJwt}", capturedAuth);
        Assert.Equal("chan-1", capturedChannelId);
        Assert.Equal("bob", capturedRecipient);
        Assert.Equal("bad_name.png", capturedFileName);
        Assert.Equal("image/png", capturedFileMime);
        Assert.Equal(payload, capturedFileBytes);
    }

    [Theory]
    [InlineData(HttpStatusCode.RequestEntityTooLarge, "payload_too_large", "File exceeds 10 MB")]
    [InlineData(HttpStatusCode.UnsupportedMediaType, "unsupported_media_type", "SVG not allowed")]
    [InlineData(HttpStatusCode.TooManyRequests, "rate_limited", "Too many uploads")]
    public async Task UploadAttachmentAsync_MapsHttpErrorsAndRedactsToken(
        HttpStatusCode status,
        string code,
        string message)
    {
        using var handler = new StubHandler(_ => ErrorResp(status, code, $"{message} token={TestJwt}"));
        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        MumboApiException ex = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.UploadAttachmentAsync([1, 2, 3], "image/jpeg", "photo.jpg", TestJwt));

        Assert.Equal(status, ex.StatusCode);
        Assert.Equal(code, ex.ErrorCode);
        Assert.Contains("[REDACTED]", ex.Message);
        Assert.DoesNotContain(TestJwt, ex.Message);
    }

    [Fact]
    public async Task UploadAttachmentAsync_RejectsDisallowedMimeAndOversizedPayloadClientSide()
    {
        bool called = false;
        using var handler = new StubHandler(_ =>
        {
            called = true;
            return JsonResp(HttpStatusCode.Created, MakeAttachment());
        });
        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        MumboApiException mimeEx = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.UploadAttachmentAsync([1, 2, 3], "image/svg+xml", "xss.svg", TestJwt));
        Assert.Equal(HttpStatusCode.UnsupportedMediaType, mimeEx.StatusCode);

        byte[] oversized = new byte[AttachmentUploadLimits.MaxUploadBytes + 1];
        MumboApiException sizeEx = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.UploadAttachmentAsync(oversized, "image/png", "huge.png", TestJwt));
        Assert.Equal(HttpStatusCode.RequestEntityTooLarge, sizeEx.StatusCode);
        Assert.False(called);
    }

    [Fact]
    public async Task DownloadAttachmentAsync_SupportsEtag304AndValidatesSecurityHeaders()
    {
        string? seenQuery = null;
        string? seenIfNoneMatch = null;
        int callCount = 0;
        byte[] imageBytes = [0xFF, 0xD8, 0xFF, 0xE0, 1, 2, 3];

        using var handler = new StubHandler(req =>
        {
            callCount++;
            seenQuery = req.RequestUri?.Query;
            seenIfNoneMatch = req.Headers.TryGetValues("If-None-Match", out IEnumerable<string>? values)
                ? values.FirstOrDefault()
                : null;

            if (callCount == 1)
            {
                var ok = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(imageBytes),
                };
                ok.Content.Headers.ContentType = new MediaTypeHeaderValue("image/jpeg");
                ok.Headers.TryAddWithoutValidation("X-Content-Type-Options", "nosniff");
                ok.Headers.ETag = new EntityTagHeaderValue("\"etag-v1\"");
                return ok;
            }

            if (callCount == 2)
            {
                var notModified = new HttpResponseMessage(HttpStatusCode.NotModified);
                notModified.Headers.ETag = new EntityTagHeaderValue("\"etag-v1\"");
                return notModified;
            }

            var badType = new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new StringContent("<svg></svg>", Encoding.UTF8, "image/svg+xml"),
            };
            badType.Headers.TryAddWithoutValidation("X-Content-Type-Options", "nosniff");
            return badType;
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        AttachmentDownloadResult first = await client.DownloadAttachmentAsync(
            ValidAttachmentId1,
            TestJwt,
            AttachmentVariant.Thumb);
        Assert.Equal("?variant=thumb", seenQuery);
        Assert.False(first.IsNotModified);
        Assert.Equal(imageBytes, first.Data);
        Assert.Equal("image/jpeg", first.MimeType);
        Assert.Equal("\"etag-v1\"", first.ETag);

        AttachmentDownloadResult second = await client.DownloadAttachmentAsync(
            ValidAttachmentId1,
            TestJwt,
            AttachmentVariant.Thumb,
            ifNoneMatch: first.ETag);
        Assert.Equal("\"etag-v1\"", seenIfNoneMatch);
        Assert.True(second.IsNotModified);

        MumboApiException svgEx = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.DownloadAttachmentAsync(ValidAttachmentId1, TestJwt, AttachmentVariant.Original));
        Assert.Equal(HttpStatusCode.UnsupportedMediaType, svgEx.StatusCode);
    }

    [Fact]
    public async Task DownloadAttachmentAsync_RejectsOversizedStreamAndBadNosniff()
    {
        int call = 0;
        using var handler = new StubHandler(_ =>
        {
            call++;
            if (call == 1)
            {
                var big = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(new byte[1024]),
                };
                big.Content.Headers.ContentType = new MediaTypeHeaderValue("image/png");
                big.Headers.TryAddWithoutValidation("X-Content-Type-Options", "nosniff");
                return big;
            }

            var badNosniff = new HttpResponseMessage(HttpStatusCode.OK)
            {
                Content = new ByteArrayContent([1, 2, 3]),
            };
            badNosniff.Content.Headers.ContentType = new MediaTypeHeaderValue("image/png");
            badNosniff.Headers.TryAddWithoutValidation("X-Content-Type-Options", "allow");
            return badNosniff;
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        MumboApiException tooBig = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.DownloadAttachmentAsync(ValidAttachmentId1, TestJwt, maxResponseBytes: 512));
        Assert.Equal(HttpStatusCode.RequestEntityTooLarge, tooBig.StatusCode);

        await Assert.ThrowsAsync<InvalidDataException>(() =>
            client.DownloadAttachmentAsync(ValidAttachmentId1, TestJwt));
    }

    [Fact]
    public void AttachmentCache_EnforcesLruByteAndEntryBounds()
    {
        var cache = new MumboAttachmentCache(maxTotalBytes: 100, maxEntries: 2);
        byte[] forty = new byte[40];
        forty[0] = 1;
        byte[] fortyB = new byte[40];
        fortyB[0] = 2;
        byte[] fortyC = new byte[40];
        fortyC[0] = 3;

        cache.Set(ValidAttachmentId1, AttachmentVariant.Thumb, forty, "image/png", "\"e1\"");
        cache.Set(ValidAttachmentId2, AttachmentVariant.Thumb, fortyB, "image/png", "\"e2\"");
        Assert.Equal(2, cache.Count);
        Assert.Equal(80, cache.TotalBytes);

        // Touch ID1 so ID2 becomes least recently used.
        Assert.True(cache.TryGet(ValidAttachmentId1, AttachmentVariant.Thumb, out CachedAttachmentEntry? hit1));
        Assert.Equal("\"e1\"", hit1.ETag);

        // Adding ID3 should evict ID2 (LRU).
        cache.Set(ValidAttachmentId3, AttachmentVariant.Thumb, fortyC, "image/png", "\"e3\"");
        Assert.Equal(2, cache.Count);
        Assert.Equal(80, cache.TotalBytes);
        Assert.False(cache.TryGet(ValidAttachmentId2, AttachmentVariant.Thumb, out _));
        Assert.True(cache.TryGet(ValidAttachmentId1, AttachmentVariant.Thumb, out _));
        Assert.True(cache.TryGet(ValidAttachmentId3, AttachmentVariant.Thumb, out _));

        // Byte-bound eviction: adding 70 bytes must evict both 40-byte entries so total <= 100.
        cache.Set(ValidAttachmentId2, AttachmentVariant.Original, new byte[70], "image/jpeg", "\"e4\"");
        Assert.Equal(1, cache.Count);
        Assert.Equal(70, cache.TotalBytes);

        // Clearing removes all entries.
        cache.Clear();
        Assert.Equal(0, cache.Count);
        Assert.Equal(0, cache.TotalBytes);
    }

    [Fact]
    public async Task SendChannelMessageAsync_EnforcesAttachmentLimits()
    {
        string? seenBody = null;
        string? seenAuth = null;

        using var handler = new StubHandler(async req =>
        {
            Assert.Equal(HttpMethod.Post, req.Method);
            Assert.Equal("/api/v1/channels/general/messages", req.RequestUri?.AbsolutePath);
            seenAuth = req.Headers.Authorization?.ToString();
            seenBody = await req.Content!.ReadAsStringAsync();

            return JsonResp(HttpStatusCode.Created, new MessageMutationResponse(
                Message: new MessageDto(
                    Id: "msg-1",
                    Seq: 1,
                    ClientMsgId: "11111111-1111-1111-1111-111111111111",
                    Scope: "channel",
                    SenderIdentity: "alice",
                    Body: "",
                    Format: "plain",
                    CreatedAt: "2026-12-25T00:00:00Z",
                    ChannelId: "general",
                    SenderDisplayName: "Alice",
                    AttachmentIds: [ValidAttachmentId1]),
                Deduplicated: false));
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        MessageMutationResponse created = await client.SendChannelMessageAsync(
            "general",
            new CreateMessageRequest(
                ClientMsgId: "11111111-1111-1111-1111-111111111111",
                Body: "",
                AttachmentIds: [ValidAttachmentId1]),
            TestJwt);

        Assert.Equal("msg-1", created.Message.Id);
        Assert.Equal($"Bearer {TestJwt}", seenAuth);
        Assert.Contains(ValidAttachmentId1, seenBody);

        string[] elevenIds = Enumerable.Range(0, 11)
            .Select(i => $"att_{i:x32}")
            .ToArray();
        await Assert.ThrowsAsync<ArgumentException>(() =>
            client.SendChannelMessageAsync(
                "general",
                new CreateMessageRequest(
                    ClientMsgId: "22222222-2222-2222-2222-222222222222",
                    Body: "too many",
                    AttachmentIds: elevenIds),
                TestJwt));
    }

    [Fact]
    public async Task SessionStore_ManagesJoinTokenAttachmentCacheAnd304Hits()
    {
        int downloadCalls = 0;
        byte[] thumbBytes = [0xFF, 0xD8, 0xFF, 0xD9];

        using var handler = new StubHandler(req =>
        {
            string path = req.RequestUri?.AbsolutePath ?? string.Empty;
            if (req.Method == HttpMethod.Get && path == "/healthz")
            {
                return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/server")
            {
                return JsonResp(HttpStatusCode.OK, new ServerInfo(
                    "Test", "0.1.0", "1", "ws://127.0.0.1:7880", "root", 2));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/channels")
            {
                return JsonResp(HttpStatusCode.OK, new ChannelsResponse(
                [
                    new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-25T00:00:00Z"),
                    new Channel("room2", "root", "Room 2", "", 1, 0, "mumbo-room2", "2026-12-25T00:00:00Z"),
                ]));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/presence")
            {
                return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            }

            if (req.Method == HttpMethod.Post && path.EndsWith("/token", StringComparison.Ordinal))
            {
                string chanId = path.Split('/')[4];
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    "ws://127.0.0.1:7880", TestJwt, chanId, $"mumbo-{chanId}", "alice", "Alice", "2099-01-01T00:00:00Z"));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/attachments")
            {
                Assert.Equal($"Bearer {TestJwt}", req.Headers.Authorization?.ToString());
                return JsonResp(HttpStatusCode.Created, MakeAttachment());
            }

            if (req.Method == HttpMethod.Get && path == $"/api/v1/attachments/{ValidAttachmentId1}")
            {
                downloadCalls++;
                Assert.Equal($"Bearer {TestJwt}", req.Headers.Authorization?.ToString());
                if (downloadCalls == 1)
                {
                    var resp = new HttpResponseMessage(HttpStatusCode.OK)
                    {
                        Content = new ByteArrayContent(thumbBytes),
                    };
                    resp.Content.Headers.ContentType = new MediaTypeHeaderValue("image/jpeg");
                    resp.Headers.TryAddWithoutValidation("X-Content-Type-Options", "nosniff");
                    resp.Headers.ETag = new EntityTagHeaderValue("\"att-etag-1\"");
                    return resp;
                }

                Assert.Equal("\"att-etag-1\"", req.Headers.GetValues("If-None-Match").First());
                return new HttpResponseMessage(HttpStatusCode.NotModified);
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/channels/root/messages")
            {
                return JsonResp(HttpStatusCode.Created, new MessageMutationResponse(
                    new MessageDto(
                        Id: "server-msg-1",
                        Seq: 10,
                        ClientMsgId: "33333333-3333-3333-3333-333333333333",
                        Scope: "channel",
                        SenderIdentity: "alice",
                        Body: "",
                        Format: "plain",
                        CreatedAt: "2026-12-25T00:00:00Z",
                        ChannelId: "root",
                        SenderDisplayName: "Alice",
                        AttachmentIds: [ValidAttachmentId1]),
                    Deduplicated: false));
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromSeconds(30));

        Assert.False(session.HasActiveJoinToken);
        await session.ConnectAsync(new ServerBookmark("b1", "Local", "http://127.0.0.1:8080", "alice", "Alice"));
        Assert.False(session.HasActiveJoinToken);

        await session.JoinChannelAsync("root");
        Assert.True(session.HasActiveJoinToken);
        Assert.DoesNotContain(TestJwt, session.ToString());

        AttachmentResponse uploaded = await session.UploadPendingAttachmentAsync(thumbBytes, "image/jpeg", "pic.jpg");
        Assert.Equal(ValidAttachmentId1, uploaded.Id);
        Assert.NotNull(session.GetAttachmentMetadata(ValidAttachmentId1));

        byte[] firstBytes = await session.LoadAttachmentBytesAsync(ValidAttachmentId1, AttachmentVariant.Thumb);
        byte[] secondBytes = await session.LoadAttachmentBytesAsync(ValidAttachmentId1, AttachmentVariant.Thumb);
        Assert.Equal(thumbBytes, firstBytes);
        Assert.Equal(thumbBytes, secondBytes);
        Assert.Equal(2, downloadCalls);

        // Sending image-only message (empty body) succeeds when attachment is provided.
        bool sent = await session.SendChatMessageAsync("root", "", [ValidAttachmentId1]);
        Assert.True(sent);
        IReadOnlyList<ChatMessage> messages = session.GetChatMessages("root");
        Assert.Contains(messages, m => m.Id == "server-msg-1" && m.AttachmentIds?.Contains(ValidAttachmentId1) == true);

        // Reject > 10 attachments cleanly.
        string[] elevenIds = Enumerable.Range(0, 11).Select(i => $"att_{i:x32}").ToArray();
        Assert.False(await session.SendChatMessageAsync("root", "too many", elevenIds));

        // Leaving clears join token, cached bytes, and metadata.
        await session.LeaveChannelAsync();
        Assert.False(session.HasActiveJoinToken);
        Assert.Equal(0, session.AttachmentCache.Count);
        Assert.Null(session.GetAttachmentMetadata(ValidAttachmentId1));

        // Rejoining and disconnecting also clears everything.
        await session.JoinChannelAsync("room2");
        Assert.True(session.HasActiveJoinToken);
        await session.DisconnectAsync();
        Assert.False(session.HasActiveJoinToken);
        Assert.Equal(0, session.AttachmentCache.Count);
    }

    [Fact]
    public void AttachmentCache_ScopesByServerUrlAndIdentity()
    {
        var cache = new MumboAttachmentCache(maxTotalBytes: 1024, maxEntries: 10);
        byte[] serverA = [1, 2, 3];
        byte[] serverB = [4, 5, 6];
        byte[] userBob = [7, 8, 9];

        cache.Set(ValidAttachmentId1, AttachmentVariant.Thumb, serverA, "image/png", "\"a\"", "https://ServerA.Example:8080/", "alice");
        cache.Set(ValidAttachmentId1, AttachmentVariant.Thumb, serverB, "image/png", "\"b\"", "https://serverb.example:8080", "alice");
        cache.Set(ValidAttachmentId1, AttachmentVariant.Thumb, userBob, "image/png", "\"c\"", "https://servera.example:8080", "bob");

        Assert.Equal(3, cache.Count);
        Assert.True(cache.TryGet(ValidAttachmentId1, AttachmentVariant.Thumb, out CachedAttachmentEntry? hitA, "https://servera.example:8080", "alice"));
        Assert.Equal(serverA, hitA.Data);
        Assert.True(cache.TryGet(ValidAttachmentId1, AttachmentVariant.Thumb, out CachedAttachmentEntry? hitB, "https://serverb.example:8080/", "alice"));
        Assert.Equal(serverB, hitB.Data);
        Assert.True(cache.TryGet(ValidAttachmentId1, AttachmentVariant.Thumb, out CachedAttachmentEntry? hitBob, "https://servera.example:8080", "bob"));
        Assert.Equal(userBob, hitBob.Data);
        Assert.False(cache.TryGet(ValidAttachmentId1, AttachmentVariant.Thumb, out _, "https://servera.example:8080", "charlie"));
    }

    [Fact]
    public async Task SessionStore_ConnectAsyncWithoutDisconnect_ClearsOldTokenAndCache()
    {
        byte[] thumbBytes = [0xFF, 0xD8, 0xFF, 0xD9];
        using var handler = new StubHandler(req =>
        {
            string path = req.RequestUri?.AbsolutePath ?? string.Empty;
            if (req.Method == HttpMethod.Get && path == "/healthz")
            {
                return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/server")
            {
                return JsonResp(HttpStatusCode.OK, new ServerInfo("Test", "0.1.0", "1", "ws://127.0.0.1:7880", "root", 1));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/channels")
            {
                return JsonResp(HttpStatusCode.OK, new ChannelsResponse([new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-25T00:00:00Z")]));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/presence")
            {
                return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            }

            if (req.Method == HttpMethod.Post && path.EndsWith("/token", StringComparison.Ordinal))
            {
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse("ws://127.0.0.1:7880", TestJwt, "root", "mumbo-root", "alice", "Alice", "2099-01-01T00:00:00Z"));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/attachments")
            {
                return JsonResp(HttpStatusCode.Created, MakeAttachment());
            }

            if (req.Method == HttpMethod.Get && path == $"/api/v1/attachments/{ValidAttachmentId1}")
            {
                var resp = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(thumbBytes),
                };
                resp.Content.Headers.ContentType = new MediaTypeHeaderValue("image/jpeg");
                resp.Headers.TryAddWithoutValidation("X-Content-Type-Options", "nosniff");
                return resp;
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromSeconds(30));

        await session.ConnectAsync(new ServerBookmark("a", "Server A", "http://127.0.0.1:8080", "alice", "Alice"));
        await session.JoinChannelAsync("root");
        _ = await session.UploadPendingAttachmentAsync(thumbBytes, "image/jpeg", "pic.jpg");
        _ = await session.LoadAttachmentBytesAsync(ValidAttachmentId1, AttachmentVariant.Thumb);
        Assert.True(session.HasActiveJoinToken);
        Assert.Equal(1, session.AttachmentCache.Count);
        Assert.NotNull(session.GetAttachmentMetadata(ValidAttachmentId1));

        // Switch directly to Server B without calling DisconnectAsync().
        await session.ConnectAsync(new ServerBookmark("b", "Server B", "http://127.0.0.2:8080", "bob", "Bob"));
        Assert.False(session.HasActiveJoinToken);
        Assert.Equal(0, session.AttachmentCache.Count);
        Assert.Null(session.GetAttachmentMetadata(ValidAttachmentId1));
    }

    [Fact]
    public async Task SessionStore_StaleInFlightDownload_DoesNotRepopulateCacheAfterClear()
    {
        var requestStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseResponse = new TaskCompletionSource<HttpResponseMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        byte[] thumbBytes = [0xFF, 0xD8, 0xFF, 0xD9];

        using var handler = new StubHandler(async req =>
        {
            string path = req.RequestUri?.AbsolutePath ?? string.Empty;
            if (req.Method == HttpMethod.Get && path == "/healthz")
            {
                return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/server")
            {
                return JsonResp(HttpStatusCode.OK, new ServerInfo("Test", "0.1.0", "1", "ws://127.0.0.1:7880", "root", 1));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/channels")
            {
                return JsonResp(HttpStatusCode.OK, new ChannelsResponse([new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-25T00:00:00Z")]));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/presence")
            {
                return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            }

            if (req.Method == HttpMethod.Post && path.EndsWith("/token", StringComparison.Ordinal))
            {
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse("ws://127.0.0.1:7880", TestJwt, "root", "mumbo-root", "alice", "Alice", "2099-01-01T00:00:00Z"));
            }

            if (req.Method == HttpMethod.Get && path == $"/api/v1/attachments/{ValidAttachmentId1}")
            {
                requestStarted.TrySetResult();
                return await releaseResponse.Task;
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromSeconds(30));

        await session.ConnectAsync(new ServerBookmark("a", "Server A", "http://127.0.0.1:8080", "alice", "Alice"));
        await session.JoinChannelAsync("root");

        Task<byte[]> downloadTask = session.LoadAttachmentBytesAsync(ValidAttachmentId1, AttachmentVariant.Thumb);
        await requestStarted.Task;

        // Leave channel while download is still in flight; this clears cache and increments epoch.
        await session.LeaveChannelAsync();
        Assert.Equal(0, session.AttachmentCache.Count);

        var ok = new HttpResponseMessage(HttpStatusCode.OK)
        {
            Content = new ByteArrayContent(thumbBytes),
        };
        ok.Content.Headers.ContentType = new MediaTypeHeaderValue("image/jpeg");
        ok.Headers.TryAddWithoutValidation("X-Content-Type-Options", "nosniff");
        releaseResponse.SetResult(ok);

        _ = await downloadTask;
        Assert.Equal(0, session.AttachmentCache.Count);
    }
}
