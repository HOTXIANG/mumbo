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

    private static string MakeId(int index) => $"att_{index:x32}";

    private static string CreateTempBaseDir()
    {
        string path = Path.Combine(Path.GetTempPath(), $"mumbo-att-test-{Guid.NewGuid():N}");
        Directory.CreateDirectory(path);
        return path;
    }

    private static void TryDeleteDir(string path)
    {
        try
        {
            if (Directory.Exists(path))
            {
                Directory.Delete(path, recursive: true);
            }
        }
        catch
        {
        }
    }

    private static async Task WaitUntilAsync(Func<bool> predicate, int timeoutMs = 5000)
    {
        DateTime deadline = DateTime.UtcNow.AddMilliseconds(timeoutMs);
        while (!predicate())
        {
            if (DateTime.UtcNow >= deadline)
            {
                throw new TimeoutException("Timed out waiting for async test condition.");
            }

            await Task.Delay(10);
        }
    }

    [Fact]
    public async Task EagerOriginalDownloads_TriggerImmediatelyDeduplicateAndRespectBoundedConcurrency()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            using var cache = new MumboAttachmentCache(
                maxTotalBytes: 1024 * 1024,
                maxEntries: 32,
                maxDiskBytes: 1024 * 1024,
                maxDiskEntries: 32,
                maxConcurrentEagerDownloads: 4,
                diskCacheBaseDirectory: tempDir);

            byte[] validPng = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4];
            var callCounts = new System.Collections.Concurrent.ConcurrentDictionary<string, int>(StringComparer.Ordinal);
            var startOrder = new System.Collections.Concurrent.ConcurrentQueue<string>();
            var gate = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            int active = 0;
            int maxObserved = 0;

            string[] ids = Enumerable.Range(1, 7).Select(MakeId).ToArray();
            // Include duplicates intentionally (newest-first order passed by caller).
            string[] withDupes = [ids[0], ids[1], ids[0], ids[2], ids[3], ids[2], ids[4], ids[5], ids[6]];

            cache.EnqueueEagerOriginalDownloads(
                withDupes,
                async (id, ct) =>
                {
                    callCounts.AddOrUpdate(id, 1, (_, prev) => prev + 1);
                    startOrder.Enqueue(id);
                    int nowActive = Interlocked.Increment(ref active);
                    while (true)
                    {
                        int prevMax = Volatile.Read(ref maxObserved);
                        if (nowActive <= prevMax || Interlocked.CompareExchange(ref maxObserved, nowActive, prevMax) == prevMax)
                        {
                            break;
                        }
                    }

                    try
                    {
                        await gate.Task.WaitAsync(ct);
                        return validPng;
                    }
                    finally
                    {
                        Interlocked.Decrement(ref active);
                    }
                });

            await WaitUntilAsync(() => cache.EagerActiveCount == 4 && Volatile.Read(ref active) == 4);
            // Calling again while active/queued must not duplicate requests.
            cache.EnqueueEagerOriginalDownloads(ids, (_, _) => throw new InvalidOperationException("Should be deduped"));
            Assert.Equal(4, cache.EagerActiveCount);
            Assert.Equal(3, cache.EagerQueuedCount);
            Assert.Equal(4, maxObserved);

            gate.SetResult();
            await WaitUntilAsync(() => ids.All(id => cache.GetOriginalDownloadState(id).IsReady));

            Assert.Equal(4, maxObserved);
            Assert.Equal(0, cache.EagerActiveCount);
            Assert.Equal(0, cache.EagerQueuedCount);
            foreach (string id in ids)
            {
                Assert.Equal(1, callCounts[id]);
                OriginalDownloadState state = cache.GetOriginalDownloadState(id);
                Assert.True(state.CanOpenQuickLook);
                Assert.True(File.Exists(state.LocalPath));

                if (!OperatingSystem.IsWindows())
                {
                    UnixFileMode fileMode = File.GetUnixFileMode(state.LocalPath!);
                    Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite, fileMode);
                }
            }

            if (!OperatingSystem.IsWindows() && cache.DiskCacheDirectory is string cacheDir)
            {
                UnixFileMode dirMode = File.GetUnixFileMode(cacheDir);
                Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute, dirMode);
            }
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }

    [Fact]
    public async Task CancelPrefetch_DoesNotCancelEagerOriginalDownload()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            using var cache = new MumboAttachmentCache(diskCacheBaseDirectory: tempDir);
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var release = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
            byte[] jpegBytes = [0xFF, 0xD8, 0xFF, 0xE0, 0x00, 0x10];

            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId1],
                async (_, ct) =>
                {
                    started.TrySetResult();
                    return await release.Task.WaitAsync(ct);
                });

            await started.Task;
            // Simulating pointer unhover must NOT cancel eager download.
            cache.CancelPrefetch(ValidAttachmentId1);
            Assert.Equal(OriginalDownloadStatus.Downloading, cache.GetOriginalDownloadState(ValidAttachmentId1).Status);

            release.SetResult(jpegBytes);
            await WaitUntilAsync(() => cache.GetOriginalDownloadState(ValidAttachmentId1).IsReady);
            Assert.True(File.Exists(cache.GetOriginalDownloadState(ValidAttachmentId1).LocalPath));
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }

    [Fact]
    public async Task StaleEpochDownload_NeverClobbersOrDeletesNewEpochEntryForSameId()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            using var cache = new MumboAttachmentCache(diskCacheBaseDirectory: tempDir);
            var oldStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseOld = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
            var newStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseNew = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
            byte[] oldBytes = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1];
            byte[] newBytes = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 2, 3, 4];
            int attempt = 0;

            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId1],
                async (_, _) =>
                {
                    int current = Interlocked.Increment(ref attempt);
                    if (current == 1)
                    {
                        oldStarted.TrySetResult();
                        return await releaseOld.Task;
                    }

                    newStarted.TrySetResult();
                    return await releaseNew.Task;
                });

            await oldStarted.Task;
            ulong oldEpoch = cache.CurrentEpoch;

            // Channel switch advances epoch and resets state to Idle.
            cache.ClearForChannelSwitch();
            Assert.True(cache.CurrentEpoch > oldEpoch);
            Assert.Equal(OriginalDownloadStatus.Idle, cache.GetOriginalDownloadState(ValidAttachmentId1).Status);

            // Re-enqueue SAME attachmentId in the new epoch.
            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId1],
                async (_, _) =>
                {
                    Interlocked.Increment(ref attempt);
                    newStarted.TrySetResult();
                    return await releaseNew.Task;
                });

            await newStarted.Task;

            // Now let the OLD-epoch download resolve late with old bytes (and ignore cancellation token).
            releaseOld.SetResult(oldBytes);
            await Task.Delay(50);

            // New epoch entry MUST remain Downloading (never clobbered by old completion).
            Assert.Equal(OriginalDownloadStatus.Downloading, cache.GetOriginalDownloadState(ValidAttachmentId1).Status);
            Assert.Equal(1, cache.EagerActiveCount);

            // Now let the NEW-epoch download complete.
            releaseNew.SetResult(newBytes);
            await WaitUntilAsync(() => cache.GetOriginalDownloadState(ValidAttachmentId1).IsReady);

            OriginalDownloadState finalState = cache.GetOriginalDownloadState(ValidAttachmentId1);
            Assert.True(finalState.IsReady);
            Assert.True(File.Exists(finalState.LocalPath));
            Assert.Equal(newBytes, await File.ReadAllBytesAsync(finalState.LocalPath!));
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }

    [Fact]
    public async Task DiskLruEviction_EmitsIdleNotDownloadingAndDeletesFile()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            var observed = new System.Collections.Concurrent.ConcurrentQueue<(string Id, OriginalDownloadStatus Status)>();
            using var cache = new MumboAttachmentCache(
                maxTotalBytes: 256,
                maxEntries: 2,
                maxDiskBytes: 100,
                maxDiskEntries: 2,
                diskCacheBaseDirectory: tempDir);
            using IDisposable sub = cache.SubscribeOriginalStateChanges((id, state) => observed.Enqueue((id, state.Status)));

            byte[] pngA = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, .. new byte[32]];
            byte[] pngB = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, .. new byte[32]];
            byte[] pngC = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, .. new byte[32]];

            string? path1 = cache.StoreOriginalFile(ValidAttachmentId1, pngA, "image/png");
            string? path2 = cache.StoreOriginalFile(ValidAttachmentId2, pngB, "image/png");
            Assert.NotNull(path1);
            Assert.NotNull(path2);
            Assert.True(File.Exists(path1));
            Assert.True(File.Exists(path2));

            // Storing ID3 exceeds maxDiskBytes (120 > 100) and maxDiskEntries (3 > 2), evicting ID1.
            string? path3 = cache.StoreOriginalFile(ValidAttachmentId3, pngC, "image/png");
            Assert.NotNull(path3);
            Assert.False(File.Exists(path1));
            Assert.Equal(OriginalDownloadStatus.Idle, cache.GetOriginalDownloadState(ValidAttachmentId1).Status);
            Assert.Equal(OriginalDownloadStatus.Ready, cache.GetOriginalDownloadState(ValidAttachmentId2).Status);
            Assert.Equal(OriginalDownloadStatus.Ready, cache.GetOriginalDownloadState(ValidAttachmentId3).Status);
            Assert.Contains(observed, e => e.Id == ValidAttachmentId1 && e.Status == OriginalDownloadStatus.Idle);

            // External removal of ID2's file also emits Idle (never perpetual spinner).
            File.Delete(path2!);
            Assert.Equal(OriginalDownloadStatus.Idle, cache.GetOriginalDownloadState(ValidAttachmentId2).Status);
            Assert.False(cache.GetOriginalDownloadState(ValidAttachmentId2).IsDownloading);
            await Task.CompletedTask;
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }

    [Fact]
    public void QuickLookOpenGate_MatchesLifecycleState()
    {
        Assert.Equal(QuickLookOpenGateDecision.BlockedNotReady, QuickLookOpenGate.Evaluate(OriginalDownloadState.Idle));
        Assert.Equal(QuickLookOpenGateDecision.BlockedDownloading, QuickLookOpenGate.Evaluate(OriginalDownloadState.Downloading));
        Assert.Equal(QuickLookOpenGateDecision.RetryRequired, QuickLookOpenGate.Evaluate(OriginalDownloadState.Failed("Request timed out")));
        Assert.Equal(QuickLookOpenGateDecision.BlockedNotReady, QuickLookOpenGate.Evaluate(OriginalDownloadState.Ready("")));
        Assert.Equal(QuickLookOpenGateDecision.Allowed, QuickLookOpenGate.Evaluate(OriginalDownloadState.Ready("/tmp/sample.png")));
    }

    [Fact]
    public async Task FailedDownload_DoesNotAutoRetryOnEnqueueAndRetryRunsAtFrontOfQueue()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            using var cache = new MumboAttachmentCache(
                maxConcurrentEagerDownloads: 1,
                diskCacheBaseDirectory: tempDir);

            byte[] png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 9, 8, 7];
            int id1Calls = 0;

            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId1],
                (_, _) =>
                {
                    id1Calls++;
                    throw new HttpRequestException($"boom Bearer {TestJwt} https://internal.example/secret");
                });

            await WaitUntilAsync(() => cache.GetOriginalDownloadState(ValidAttachmentId1).IsFailed);
            OriginalDownloadState failed = cache.GetOriginalDownloadState(ValidAttachmentId1);
            Assert.Equal("Unable to reach server", failed.ErrorMessage);
            Assert.DoesNotContain(TestJwt, failed.ErrorMessage);
            Assert.DoesNotContain("internal.example", failed.ErrorMessage);
            Assert.Equal(1, id1Calls);

            // Passive re-render / re-enqueue must NOT auto-retry a Failed entry.
            cache.EnqueueEagerOriginalDownloads([ValidAttachmentId1], (_, _) => Task.FromResult(png));
            await Task.Delay(30);
            Assert.Equal(OriginalDownloadStatus.Failed, cache.GetOriginalDownloadState(ValidAttachmentId1).Status);
            Assert.Equal(1, id1Calls);

            // Block concurrency slot with ID2, enqueue ID3 behind it, then Retry ID1 -> ID1 must run before ID3.
            var releaseId2 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var id2Started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var executionOrder = new System.Collections.Concurrent.ConcurrentQueue<string>();

            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId2, ValidAttachmentId3],
                async (id, ct) =>
                {
                    executionOrder.Enqueue(id);
                    if (id == ValidAttachmentId2)
                    {
                        id2Started.TrySetResult();
                        await releaseId2.Task.WaitAsync(ct);
                    }

                    return png;
                });

            await id2Started.Task;
            cache.RetryOriginalDownload(
                ValidAttachmentId1,
                (id, _) =>
                {
                    executionOrder.Enqueue(id);
                    return Task.FromResult(png);
                },
                mimeType: "image/png");

            releaseId2.SetResult();
            await WaitUntilAsync(() =>
                cache.GetOriginalDownloadState(ValidAttachmentId1).IsReady
                && cache.GetOriginalDownloadState(ValidAttachmentId2).IsReady
                && cache.GetOriginalDownloadState(ValidAttachmentId3).IsReady);

            string[] order = executionOrder.ToArray();
            Assert.Equal([ValidAttachmentId2, ValidAttachmentId1, ValidAttachmentId3], order);
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }

    [Fact]
    public async Task StateObservers_AreInvokedStrictlyOutsideLocks_IncludingQueuedDiskCacheHit()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            using var cache = new MumboAttachmentCache(
                maxConcurrentEagerDownloads: 1,
                diskCacheBaseDirectory: tempDir);

            byte[] png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 5, 6];
            var releaseBlocker = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var blockerStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            bool sawQueuedDiskHitReady = false;
            Exception? crossThreadError = null;

            using IDisposable sub = cache.SubscribeOriginalStateChanges((id, state) =>
            {
                if (id == ValidAttachmentId2 && state.Status == OriginalDownloadStatus.Ready)
                {
                    sawQueuedDiskHitReady = true;
                }

                // If the cache lock were held during observer callback, a separate thread calling
                // GetOriginalDownloadState / DiskCount would deadlock beyond 2s.
                Task probe = Task.Run(() =>
                {
                    _ = cache.DiskCount;
                    _ = cache.EagerActiveCount;
                    _ = cache.GetOriginalDownloadState(id);
                });
                if (!probe.Wait(TimeSpan.FromSeconds(2)))
                {
                    crossThreadError = new InvalidOperationException("Deadlock detected: observer invoked while holding cache lock.");
                }
            });

            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId1, ValidAttachmentId2],
                async (id, ct) =>
                {
                    if (id == ValidAttachmentId1)
                    {
                        blockerStarted.TrySetResult();
                        await releaseBlocker.Task.WaitAsync(ct);
                    }

                    return png;
                });

            await blockerStarted.Task;
            // Populate disk cache for ID2 while ID2 is still queued behind ID1.
            _ = cache.StoreOriginalFile(ValidAttachmentId2, png, "image/png");
            Assert.True(sawQueuedDiskHitReady);

            // Release blocker so PumpEagerQueue dequeues ID2 and hits disk cache on dequeue.
            releaseBlocker.SetResult();
            await WaitUntilAsync(() =>
                cache.GetOriginalDownloadState(ValidAttachmentId1).IsReady
                && cache.GetOriginalDownloadState(ValidAttachmentId2).IsReady);

            Assert.Null(crossThreadError);
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }

    [Fact]
    public async Task ClearForChannelSwitchAndServerSwitch_CancelsDeletesFilesAndEmitsIdle()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            using var cache = new MumboAttachmentCache(diskCacheBaseDirectory: tempDir);
            byte[] png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2];
            var started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var cancelled = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

            string? savedPath = cache.StoreOriginalFile(ValidAttachmentId1, png, "image/png");
            string? dirPath = cache.DiskCacheDirectory;
            Assert.NotNull(savedPath);
            Assert.NotNull(dirPath);
            Assert.True(File.Exists(savedPath));

            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId2],
                async (_, ct) =>
                {
                    started.TrySetResult();
                    try
                    {
                        await Task.Delay(TimeSpan.FromSeconds(30), ct);
                        return png;
                    }
                    catch (OperationCanceledException)
                    {
                        cancelled.TrySetResult();
                        throw;
                    }
                });

            await started.Task;
            cache.ClearForChannelSwitch();

            await cancelled.Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert.False(File.Exists(savedPath));
            Assert.False(Directory.Exists(dirPath));
            Assert.Equal(0, cache.DiskCount);
            Assert.Equal(0, cache.EagerActiveCount);
            Assert.Equal(0, cache.EagerQueuedCount);
            Assert.Equal(OriginalDownloadStatus.Idle, cache.GetOriginalDownloadState(ValidAttachmentId1).Status);
            Assert.Equal(OriginalDownloadStatus.Idle, cache.GetOriginalDownloadState(ValidAttachmentId2).Status);

            // Stress rapid concurrent Enqueue + ClearForServerSwitch for zero ObjectDisposedException (single-owner CTS).
            for (int i = 0; i < 20; i++)
            {
                cache.EnqueueEagerOriginalDownloads(
                    [ValidAttachmentId1, ValidAttachmentId2, ValidAttachmentId3],
                    async (_, ct) =>
                    {
                        await Task.Delay(1, ct);
                        return png;
                    });
                cache.ClearForServerSwitch();
            }

            Assert.Equal(0, cache.EagerActiveCount);
            Assert.Equal(0, cache.EagerQueuedCount);
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }

    [Fact]
    public void SanitizeFailureMessage_NeverLeaksSecrets()
    {
        var timeoutMsg = MumboAttachmentCache.SanitizeFailureMessage(new TaskCanceledException($"timeout {TestJwt}"));
        var api401 = MumboAttachmentCache.SanitizeFailureMessage(new MumboApiException(HttpStatusCode.Unauthorized, "unauthorized", $"bad {TestJwt}"));
        var api404 = MumboAttachmentCache.SanitizeFailureMessage(new MumboApiException(HttpStatusCode.NotFound, "not_found", $"missing {TestJwt}"));
        var httpMsg = MumboAttachmentCache.SanitizeFailureMessage(new HttpRequestException($"failed {TestJwt}"));
        var ioMsg = MumboAttachmentCache.SanitizeFailureMessage(new IOException($"broken pipe {TestJwt}"));
        var genericMsg = MumboAttachmentCache.SanitizeFailureMessage(new InvalidOperationException($"secret={TestJwt}"));

        Assert.Equal("Request timed out", timeoutMsg);
        Assert.Equal("Access denied", api401);
        Assert.Equal("Image not found", api404);
        Assert.Equal("Unable to reach server", httpMsg);
        Assert.Equal("Network connection lost", ioMsg);
        Assert.Equal("Download failed", genericMsg);
        foreach (string msg in new[] { timeoutMsg, api401, api404, httpMsg, ioMsg, genericMsg })
        {
            Assert.DoesNotContain(TestJwt, msg);
        }
    }

    [Fact]
    public void QuickLookSizing_ClampsBetween360x280And78PercentViewportWithoutUpscaling()
    {
        // Tiny image clamps up to 360x280 minimum
        (double tinyW, double tinyH) = PhotoStackMath.ComputeQuickLookSize(120, 80, backingScale: 1.0, viewportWidth: 1440, viewportHeight: 900);
        Assert.Equal(360.0, tinyW);
        Assert.Equal(280.0, tinyH);

        // 100%-scale cap: 800x600 at 2x = 400x300 logical (no upscale to 78% viewport)
        (double midW, double midH) = PhotoStackMath.ComputeQuickLookSize(800, 600, backingScale: 2.0, viewportWidth: 1440, viewportHeight: 900);
        Assert.Equal(400.0, midW);
        Assert.Equal(300.0, midH);

        // Large 4K image clamps to <= 78% of viewport preserving aspect ratio
        (double bigW, double bigH) = PhotoStackMath.ComputeQuickLookSize(3840, 2160, backingScale: 1.0, viewportWidth: 1280, viewportHeight: 800);
        Assert.True(bigW <= Math.Floor(1280 * 0.78));
        Assert.True(bigH <= Math.Floor(800 * 0.78));
        Assert.InRange(bigW / bigH, 1.75, 1.80);

        // Unknown dimensions fall back to min(640, maxW) x min(480, maxH)
        (double fbW, double fbH) = PhotoStackMath.ComputeQuickLookSize(0, 0, backingScale: 1.0, viewportWidth: 1440, viewportHeight: 900);
        Assert.Equal(640.0, fbW);
        Assert.Equal(480.0, fbH);
    }

    [Fact]
    public void OriginZoomTransform_ComputesExactThumbnailCenterDeltasAndScale()
    {
        (double scale, double dx, double dy) = PhotoStackMath.ComputeOriginZoomTransform(
            originX: 100.0,
            originY: 200.0,
            originWidth: 200.0,
            originHeight: 150.0,
            targetX: 300.0,
            targetY: 150.0,
            targetWidth: 800.0,
            targetHeight: 600.0);

        Assert.Equal(0.25, scale, precision: 6);
        Assert.Equal(-500.0, dx, precision: 6); // (100+100) - (300+400)
        Assert.Equal(-175.0, dy, precision: 6); // (200+75) - (150+300)

        (double fbScale, double fbX, double fbY) = PhotoStackMath.ComputeOriginZoomTransform(0, 0, 0, 0, 100, 100, 400, 300);
        Assert.Equal(0.92, fbScale);
        Assert.Equal(0.0, fbX);
        Assert.Equal(12.0, fbY);
    }

    [Fact]
    public void PhotoStackMath_WheelAccumulationDebounceAndDragTilt()
    {
        // Partial vertical/horizontal ticks accumulate before committing a single card flip
        WheelStepResult r1 = PhotoStackMath.ConsumeWheelStep(0.0, -40.0);
        Assert.Equal(0, r1.StepDelta);
        Assert.Equal(-40.0, r1.Remainder);

        WheelStepResult r2 = PhotoStackMath.ConsumeWheelStep(r1.Remainder, -65.0);
        Assert.Equal(1, r2.StepDelta);
        Assert.Equal(0.0, r2.Remainder);

        // Direction reversal resets stale accumulator immediately
        WheelStepResult rev = PhotoStackMath.ConsumeWheelStep(-60.0, 120.0);
        Assert.Equal(-1, rev.StepDelta);
        Assert.Equal(0.0, rev.Remainder);

        // Debounce gate prevents multi-card overskip
        Assert.True(PhotoStackMath.ShouldCycleOnWheel(0, 1000));
        Assert.False(PhotoStackMath.ShouldCycleOnWheel(1000, 1050, debounceMs: 90));
        Assert.True(PhotoStackMath.ShouldCycleOnWheel(1000, 1090, debounceMs: 90));

        // Card drag tilt is symmetric and clamped to [-7, +7] degrees
        Assert.Equal(0.0, PhotoStackMath.ComputeCardDragTiltDegrees(0.0));
        Assert.Equal(7.0, PhotoStackMath.ComputeCardDragTiltDegrees(500.0), precision: 6);
        Assert.Equal(-7.0, PhotoStackMath.ComputeCardDragTiltDegrees(-500.0), precision: 6);
        Assert.True(PhotoStackMath.ComputeCardDragTiltDegrees(48.0) > 0.0);
    }

    [Fact]
    public void PhotoStackCornerColorMath_SamplesBottomLeftAndRightHalves()
    {
        const int w = 4;
        const int h = 4;
        byte[] bgra = new byte[w * h * 4];
        for (int y = 0; y < h; y++)
        {
            for (int x = 0; x < w; x++)
            {
                int idx = ((y * w) + x) * 4;
                bool rightHalf = x >= 2;
                bool topHalf = y < 2;
                // Left side: red/blue; Right side: green/yellow (BGRA order)
                byte r = rightHalf ? (topHalf ? (byte)10 : (byte)200) : (topHalf ? (byte)220 : (byte)20);
                byte g = rightHalf ? (topHalf ? (byte)180 : (byte)210) : (topHalf ? (byte)30 : (byte)40);
                byte b = rightHalf ? (topHalf ? (byte)40 : (byte)50) : (topHalf ? (byte)50 : (byte)230);
                bgra[idx] = b;
                bgra[idx + 1] = g;
                bgra[idx + 2] = r;
                bgra[idx + 3] = 255;
            }
        }

        Assert.True(PhotoStackCornerColorMath.TrySampleBottomCornerBgra8(bgra, w, h, isPhysicalRight: true, out var rTop, out var rBot, sampleSize: 2));
        Assert.Equal((200, 210, 50), rTop);
        Assert.Equal((200, 210, 50), rBot);

        Assert.True(PhotoStackCornerColorMath.TrySampleBottomCornerBgra8(bgra, w, h, isPhysicalRight: false, out var lTop, out var lBot, sampleSize: 2));
        Assert.Equal((20, 40, 230), lTop);
        Assert.Equal((20, 40, 230), lBot);

        Assert.False(PhotoStackCornerColorMath.TrySampleBottomCornerBgra8([], 4, 4, true, out _, out _));
    }

    [Fact]
    public void ServerInfoAndAttachmentDto_DecodeRetentionHdrAndLivePhotoFields_WithBackwardCompat()
    {
        const string legacyServerJson = """
        {
          "name": "Legacy",
          "version": "0.1.0",
          "protocol_version": "1",
          "livekit_url": "ws://127.0.0.1:7880",
          "root_channel_id": "root",
          "channel_count": 1
        }
        """;
        ServerInfo? legacyServer = JsonSerializer.Deserialize<ServerInfo>(legacyServerJson);
        Assert.NotNull(legacyServer);
        Assert.Null(legacyServer!.RetentionPolicy);

        const string retentionServerJson = """
        {
          "name": "Modern",
          "version": "0.2.0",
          "protocol_version": "1",
          "livekit_url": "ws://127.0.0.1:7880",
          "root_channel_id": "root",
          "channel_count": 2,
          "retention_policy": {
            "message_retention_seconds": 2592000,
            "attachment_retention_seconds": 604800,
            "max_retention_seconds": 7776000
          }
        }
        """;
        ServerInfo? modernServer = JsonSerializer.Deserialize<ServerInfo>(retentionServerJson);
        Assert.NotNull(modernServer?.RetentionPolicy);
        Assert.Equal(2592000, modernServer!.RetentionPolicy!.MessageRetentionSeconds);
        Assert.Equal(604800, modernServer.RetentionPolicy.AttachmentRetentionSeconds);
        Assert.Equal(7776000, modernServer.RetentionPolicy.MaxRetentionSeconds);
        Assert.Equal(7, modernServer.RetentionPolicy.AttachmentRetentionDays);
        Assert.Equal(30, modernServer.RetentionPolicy.MessageRetentionDays);

        const string legacyAttachmentJson = """
        {
          "id": "att_0123456789abcdef0123456789abcdef",
          "mime_type": "image/jpeg",
          "width": 1200,
          "height": 800,
          "size_bytes": 12345,
          "url": "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=original",
          "thumb_url": "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=thumb",
          "created_at": "2026-12-25T00:00:00Z"
        }
        """;
        AttachmentResponse? legacyAtt = JsonSerializer.Deserialize<AttachmentResponse>(legacyAttachmentJson);
        Assert.NotNull(legacyAtt);
        Assert.False(legacyAtt!.Encrypted);
        Assert.False(legacyAtt.IsHdr);
        Assert.False(legacyAtt.IsHdrEnabled);
        Assert.False(legacyAtt.IsLivePhoto);
        Assert.Null(legacyAtt.HdrFormat);
        Assert.Null(legacyAtt.MediaKind);
        Assert.Null(legacyAtt.LiveVideoUrl);

        const string liveHdrJson = """
        {
          "id": "att_0123456789abcdef0123456789abcdef",
          "mime_type": "image/jpeg",
          "width": 1600,
          "height": 1200,
          "size_bytes": 98765,
          "url": "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=original",
          "thumb_url": "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=thumb",
          "created_at": "2026-12-25T00:00:00Z",
          "is_hdr": true,
          "hdr_format": "gain_map_jpeg",
          "media_kind": "live_photo",
          "live_video_mime_type": "video/quicktime",
          "live_video_size_bytes": 420000,
          "live_video_etag": "\"lv-etag-1\"",
          "live_video_duration_ms": 2400,
          "live_video_url": "/api/v1/attachments/att_0123456789abcdef0123456789abcdef?variant=live_video"
        }
        """;
        AttachmentResponse? liveHdr = JsonSerializer.Deserialize<AttachmentResponse>(liveHdrJson);
        Assert.NotNull(liveHdr);
        Assert.True(liveHdr!.IsHdrEnabled);
        Assert.Equal("gain_map_jpeg", liveHdr.HdrFormat);
        Assert.True(liveHdr.IsLivePhoto);
        Assert.Equal("live_photo", liveHdr.MediaKind);
        Assert.Equal("video/quicktime", liveHdr.LiveVideoMimeType);
        Assert.Equal(420000, liveHdr.LiveVideoSizeBytes);
        Assert.Equal("\"lv-etag-1\"", liveHdr.LiveVideoETag);
        Assert.Equal(2400, liveHdr.LiveVideoDurationMs);
        Assert.Contains("variant=live_video", liveHdr.LiveVideoUrl);

        // Encrypted attachments never report plaintext HDR or Live Photo display flags.
        AttachmentResponse encryptedAtt = liveHdr with { Encrypted = true };
        Assert.False(encryptedAtt.IsHdrEnabled);
        Assert.False(encryptedAtt.IsLivePhoto);
    }

    [Fact]
    public void AttachmentUploadLimits_LiveVideoConstantsAndVariantScopedMimeAllowlist()
    {
        Assert.Equal(15 * 1024 * 1024, AttachmentUploadLimits.MaxLiveVideoBytes);
        Assert.Equal(6000, AttachmentUploadLimits.MaxLiveVideoDurationMs);
        Assert.Equal("live_video", AttachmentVariant.LiveVideo.ToWireName());
        Assert.Equal("thumb", AttachmentVariant.Thumb.ToWireName());
        Assert.Equal("original", AttachmentVariant.Original.ToWireName());

        Assert.True(AttachmentUploadLimits.IsAllowedLiveVideoMimeType("video/mp4"));
        Assert.True(AttachmentUploadLimits.IsAllowedLiveVideoMimeType("video/quicktime; codecs=hvc1"));
        Assert.False(AttachmentUploadLimits.IsAllowedLiveVideoMimeType("image/jpeg"));
        Assert.False(AttachmentUploadLimits.IsAllowedLiveVideoMimeType("image/svg+xml"));
        Assert.False(AttachmentUploadLimits.IsAllowedLiveVideoMimeType("text/html"));

        Assert.True(AttachmentUploadLimits.IsAllowedMimeType("video/mp4", AttachmentVariant.LiveVideo));
        Assert.False(AttachmentUploadLimits.IsAllowedMimeType("video/mp4", AttachmentVariant.Original));
        Assert.False(AttachmentUploadLimits.IsAllowedMimeType("image/png", AttachmentVariant.LiveVideo));
        Assert.False(AttachmentUploadLimits.IsAllowedMimeType("image/svg+xml", AttachmentVariant.LiveVideo));
        Assert.False(AttachmentUploadLimits.IsAllowedMimeType("text/html", AttachmentVariant.LiveVideo));
        Assert.True(AttachmentUploadLimits.IsAllowedMimeType("image/webp", AttachmentVariant.Thumb));
    }

    [Fact]
    public async Task DownloadAttachmentAsync_LiveVideoRange206MimeValidationAnd410Redaction()
    {
        byte[] chunk = [0x00, 0x00, 0x00, 0x18, (byte)'f', (byte)'t', (byte)'y', (byte)'p', (byte)'q', (byte)'t', (byte)' ', (byte)' '];
        string? seenQuery = null;
        string? seenRange = null;
        int call = 0;

        using var handler = new StubHandler(req =>
        {
            call++;
            seenQuery = req.RequestUri?.Query;
            seenRange = req.Headers.TryGetValues("Range", out IEnumerable<string>? rVals)
                ? rVals.FirstOrDefault()
                : null;

            if (call == 1)
            {
                var partial = new HttpResponseMessage(HttpStatusCode.PartialContent)
                {
                    Content = new ByteArrayContent(chunk),
                };
                partial.Content.Headers.ContentType = new MediaTypeHeaderValue("video/quicktime");
                partial.Content.Headers.ContentRange = new ContentRangeHeaderValue(0, chunk.Length - 1, 4096);
                partial.Headers.TryAddWithoutValidation("Accept-Ranges", "bytes");
                partial.Headers.TryAddWithoutValidation("X-Content-Type-Options", "nosniff");
                partial.Headers.ETag = new EntityTagHeaderValue("\"lv-1\"");
                return partial;
            }

            if (call == 2)
            {
                var badImage = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent([1, 2, 3]),
                };
                badImage.Content.Headers.ContentType = new MediaTypeHeaderValue("image/svg+xml");
                badImage.Headers.TryAddWithoutValidation("X-Content-Type-Options", "nosniff");
                return badImage;
            }

            if (call == 3)
            {
                var badHtml = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new StringContent("<html></html>", Encoding.UTF8, "text/html"),
                };
                badHtml.Headers.TryAddWithoutValidation("X-Content-Type-Options", "nosniff");
                return badHtml;
            }

            return ErrorResp(HttpStatusCode.Gone, "attachment_expired", $"Expired token={TestJwt}");
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        AttachmentDownloadResult partialResult = await client.DownloadAttachmentAsync(
            ValidAttachmentId1,
            TestJwt,
            AttachmentVariant.LiveVideo,
            rangeHeader: "bytes=0-11");
        Assert.Equal("?variant=live_video", seenQuery);
        Assert.Equal("bytes=0-11", seenRange);
        Assert.True(partialResult.IsPartialContent);
        Assert.False(partialResult.IsExpired);
        Assert.Equal("video/quicktime", partialResult.MimeType);
        Assert.Equal("bytes", partialResult.AcceptRanges);
        Assert.Equal(4096, partialResult.TotalLength);
        Assert.Equal("bytes 0-11/4096", partialResult.ContentRange);
        Assert.Equal(chunk, partialResult.Data);

        MumboApiException svgEx = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.DownloadAttachmentAsync(ValidAttachmentId1, TestJwt, AttachmentVariant.LiveVideo));
        Assert.Equal(HttpStatusCode.UnsupportedMediaType, svgEx.StatusCode);

        MumboApiException htmlEx = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.DownloadAttachmentAsync(ValidAttachmentId1, TestJwt, AttachmentVariant.LiveVideo));
        Assert.Equal(HttpStatusCode.UnsupportedMediaType, htmlEx.StatusCode);

        MumboApiException expiredEx = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.DownloadAttachmentAsync(ValidAttachmentId1, TestJwt, AttachmentVariant.LiveVideo));
        Assert.Equal(HttpStatusCode.Gone, expiredEx.StatusCode);
        Assert.True(expiredEx.IsAttachmentExpired);
        Assert.Equal("attachment_expired", expiredEx.ErrorCode);
        Assert.Contains("[REDACTED]", expiredEx.Message);
        Assert.DoesNotContain(TestJwt, expiredEx.Message);
    }

    [Fact]
    public async Task UploadAttachmentLiveVideoAsync_ValidatesCapsMimeAndRedactsErrors()
    {
        byte[] movBytes = [0x00, 0x00, 0x00, 0x18, (byte)'f', (byte)'t', (byte)'y', (byte)'p', (byte)'q', (byte)'t', (byte)' ', (byte)' '];
        string? capturedMime = null;
        string? capturedAuth = null;
        int call = 0;

        using var handler = new StubHandler(req =>
        {
            call++;
            Assert.Equal(HttpMethod.Put, req.Method);
            Assert.Equal($"/api/v1/attachments/{ValidAttachmentId1}/live-video", req.RequestUri?.AbsolutePath);
            capturedAuth = req.Headers.Authorization?.ToString();
            capturedMime = req.Content?.Headers.ContentType?.MediaType;

            if (call == 1)
            {
                return JsonResp(HttpStatusCode.OK, MakeAttachment() with
                {
                    MediaKind = "live_photo",
                    LiveVideoMimeType = "video/quicktime",
                    LiveVideoSizeBytes = movBytes.Length,
                    LiveVideoDurationMs = 1500,
                    LiveVideoUrl = $"/api/v1/attachments/{ValidAttachmentId1}?variant=live_video",
                });
            }

            return ErrorResp(HttpStatusCode.Gone, "attachment_expired", $"Expired jwt={TestJwt}");
        });

        using var http = new HttpClient(handler);
        var client = new MumboApiClient("http://127.0.0.1:8080", http);

        AttachmentResponse updated = await client.UploadAttachmentLiveVideoAsync(
            ValidAttachmentId1,
            movBytes,
            "video/quicktime",
            TestJwt);
        Assert.True(updated.IsLivePhoto);
        Assert.Equal($"Bearer {TestJwt}", capturedAuth);
        Assert.Equal("video/quicktime", capturedMime);

        // Client-side guards reject disallowed MIME and >15 MiB payloads without hitting network.
        int callsBeforeGuards = call;
        MumboApiException badMime = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.UploadAttachmentLiveVideoAsync(ValidAttachmentId1, movBytes, "image/svg+xml", TestJwt));
        Assert.Equal(HttpStatusCode.UnsupportedMediaType, badMime.StatusCode);

        byte[] oversized = new byte[AttachmentUploadLimits.MaxLiveVideoBytes + 1];
        MumboApiException tooBig = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.UploadAttachmentLiveVideoAsync(ValidAttachmentId1, oversized, "video/mp4", TestJwt));
        Assert.Equal(HttpStatusCode.RequestEntityTooLarge, tooBig.StatusCode);
        Assert.Equal(callsBeforeGuards, call);

        MumboApiException gone = await Assert.ThrowsAsync<MumboApiException>(() =>
            client.UploadAttachmentLiveVideoAsync(ValidAttachmentId1, movBytes, "video/mp4", TestJwt));
        Assert.True(gone.IsAttachmentExpired);
        Assert.Contains("[REDACTED]", gone.Message);
        Assert.DoesNotContain(TestJwt, gone.Message);
    }

    [Fact]
    public async Task AttachmentCache_ExpiredIsTerminalAndEvictsAllVariants_AndLiveVideoClearedOnSwitch()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            using var cache = new MumboAttachmentCache(
                maxTotalBytes: 1024 * 1024,
                maxEntries: 32,
                maxDiskBytes: 1024 * 1024,
                maxDiskEntries: 32,
                maxConcurrentEagerDownloads: 2,
                diskCacheBaseDirectory: tempDir);

            byte[] png = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2];
            byte[] mp4 = [0x00, 0x00, 0x00, 0x18, (byte)'f', (byte)'t', (byte)'y', (byte)'p', (byte)'i', (byte)'s', (byte)'o', (byte)'m'];

            cache.Set(ValidAttachmentId1, AttachmentVariant.Thumb, png, "image/png", "\"t1\"", "https://srv.example", "alice");
            string? origPath = cache.StoreOriginalFile(ValidAttachmentId1, png, "image/png", "https://srv.example", "alice");
            string? livePath = cache.StoreLiveVideoFile(ValidAttachmentId1, mp4, "video/mp4", "https://srv.example", "alice");
            Assert.NotNull(origPath);
            Assert.NotNull(livePath);
            Assert.True(File.Exists(origPath));
            Assert.True(File.Exists(livePath));
            // LiveVideo is never mirrored into the in-memory image cache.
            Assert.False(cache.TryGet(ValidAttachmentId1, AttachmentVariant.LiveVideo, out _, "https://srv.example", "alice"));
            Assert.Equal(livePath, cache.GetCachedLiveVideoFilePath(ValidAttachmentId1, "https://srv.example", "alice"));
            Assert.Null(cache.GetCachedLiveVideoFilePath(ValidAttachmentId1, "https://other.example", "alice"));

            if (!OperatingSystem.IsWindows())
            {
                UnixFileMode dirMode = File.GetUnixFileMode(Path.GetDirectoryName(livePath)!);
                UnixFileMode fileMode = File.GetUnixFileMode(livePath!);
                Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite | UnixFileMode.UserExecute, dirMode);
                Assert.Equal(UnixFileMode.UserRead | UnixFileMode.UserWrite, fileMode);
            }

            // MarkExpired evicts thumb/original/live_video entries and blocks Quick Look / retries.
            cache.MarkExpired(ValidAttachmentId1, "https://srv.example", "alice");
            Assert.Equal(OriginalDownloadStatus.Expired, cache.GetOriginalDownloadState(ValidAttachmentId1, "https://srv.example", "alice").Status);
            Assert.Equal(QuickLookOpenGateDecision.BlockedExpired, QuickLookOpenGate.Evaluate(OriginalDownloadState.Expired));
            Assert.False(cache.TryGet(ValidAttachmentId1, AttachmentVariant.Thumb, out _, "https://srv.example", "alice"));
            Assert.False(cache.TryGet(ValidAttachmentId1, AttachmentVariant.Original, out _, "https://srv.example", "alice"));
            Assert.Null(cache.GetCachedLiveVideoFilePath(ValidAttachmentId1, "https://srv.example", "alice"));
            Assert.False(File.Exists(origPath));
            Assert.False(File.Exists(livePath));

            int retryCalls = 0;
            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId1],
                (_, _) => { retryCalls++; return Task.FromResult(png); },
                serverUrl: "https://srv.example",
                identity: "alice");
            cache.RetryOriginalDownload(
                ValidAttachmentId1,
                (_, _) => { retryCalls++; return Task.FromResult(png); },
                serverUrl: "https://srv.example",
                identity: "alice");
            await Task.Delay(50);
            Assert.Equal(0, retryCalls);

            // Eager worker 410 Gone marks Expired and pumps subsequent queued items.
            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId2, ValidAttachmentId3],
                (id, _) =>
                {
                    if (id == ValidAttachmentId2)
                    {
                        throw new MumboApiException(HttpStatusCode.Gone, "attachment_expired", "expired");
                    }

                    return Task.FromResult(png);
                },
                serverUrl: "https://srv.example",
                identity: "alice");
            await WaitUntilAsync(() =>
                cache.GetOriginalDownloadState(ValidAttachmentId2, "https://srv.example", "alice").IsExpired
                && cache.GetOriginalDownloadState(ValidAttachmentId3, "https://srv.example", "alice").IsReady);

            // Live video disk cache clears deterministically on channel switch.
            string? livePath2 = cache.StoreLiveVideoFile(ValidAttachmentId3, mp4, "video/mp4", "https://srv.example", "alice");
            Assert.NotNull(livePath2);
            Assert.True(File.Exists(livePath2));
            cache.ClearForChannelSwitch();
            Assert.False(File.Exists(livePath2));
            Assert.Equal(0, cache.DiskCount);
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }

    [Fact]
    public void PureHelpers_BadgeVisibilityAudioPolicyAndExpiredLabels()
    {
        AttachmentResponse liveHdr = MakeAttachment() with
        {
            IsHdr = true,
            HdrFormat = "gain_map_jpeg",
            MediaKind = "live_photo",
            LiveVideoUrl = $"/api/v1/attachments/{ValidAttachmentId1}?variant=live_video",
        };

        MediaBadgeVisibility visible = MediaBadgeVisibility.Compute(liveHdr, isExpired: false);
        Assert.True(visible.ShowLiveBadge);
        Assert.True(visible.ShowHdrBadge);

        MediaBadgeVisibility expired = MediaBadgeVisibility.Compute(liveHdr, isExpired: true);
        Assert.False(expired.ShowLiveBadge);
        Assert.False(expired.ShowHdrBadge);

        MediaBadgeVisibility encrypted = MediaBadgeVisibility.Compute(liveHdr with { Encrypted = true }, isExpired: false);
        Assert.False(encrypted.ShowLiveBadge);
        Assert.False(encrypted.ShowHdrBadge);

        Assert.True(LivePhotoPlaybackAudioPolicy.ShouldDefaultMuted(isVoiceCallActive: true, isDeafened: false, isHoverTriggered: false));
        Assert.True(LivePhotoPlaybackAudioPolicy.ShouldDefaultMuted(isVoiceCallActive: false, isDeafened: true, isHoverTriggered: false));
        Assert.True(LivePhotoPlaybackAudioPolicy.ShouldDefaultMuted(isVoiceCallActive: false, isDeafened: false, isHoverTriggered: true));
        Assert.False(LivePhotoPlaybackAudioPolicy.ShouldDefaultMuted(isVoiceCallActive: false, isDeafened: false, isHoverTriggered: false));

        var state = new LivePhotoPlaybackState();
        state.BeginPlayback(isVoiceCallActive: true, isDeafened: false, isHoverTriggered: false);
        Assert.True(state.IsPlaying);
        Assert.True(state.IsMuted);
        state.ToggleAudio();
        Assert.False(state.IsMuted);
        Assert.True(state.HasExplicitUserUnmute);
        state.EndPlayback();
        Assert.False(state.IsPlaying);
        Assert.True(state.IsMuted);
        Assert.False(state.HasExplicitUserUnmute);

        var policy = new RetentionPolicyInfo(
            MessageRetentionSeconds: 30 * 86400L,
            AttachmentRetentionSeconds: 7 * 86400L,
            MaxRetentionSeconds: 90 * 86400L);
        Assert.Equal("Media expired", ExpiredMediaLabel.FormatTitle("en-US"));
        Assert.Equal("图片已过期", ExpiredMediaLabel.FormatTitle("zh-Hans"));
        Assert.Equal("Retention: 7d", ExpiredMediaLabel.FormatRetentionCaption(policy, "en-US"));
        Assert.Equal("保留期：7 天", ExpiredMediaLabel.FormatRetentionCaption(policy, "zh-CN"));
        Assert.Null(ExpiredMediaLabel.FormatRetentionCaption(null, "en-US"));

        Uri winUri = MediaFileUriHelper.FromLocalPath(@"C:\Users\A#B 100%\temp\clip?1.mov");
        Assert.Equal("file", winUri.Scheme);
        Assert.Contains("A%23B%20100%25", winUri.AbsoluteUri);
        Assert.Contains("clip%3F1.mov", winUri.AbsoluteUri);
        Assert.True(string.IsNullOrEmpty(winUri.Fragment));

        Uri posixUri = MediaFileUriHelper.FromLocalPath("/tmp/mumbo #1/clip%20test.mp4");
        Assert.Equal("file", posixUri.Scheme);
        Assert.True(string.IsNullOrEmpty(posixUri.Fragment));
        Assert.Contains("mumbo%20%231", posixUri.AbsoluteUri);
        Assert.Contains("clip%2520test.mp4", posixUri.AbsoluteUri);
    }

    [Fact]
    public async Task SessionStore_Handles410WithoutToastSpam_AndClearsLiveVideoOnChannelSwitch()
    {
        byte[] mp4 = [0x00, 0x00, 0x00, 0x18, (byte)'f', (byte)'t', (byte)'y', (byte)'p', (byte)'i', (byte)'s', (byte)'o', (byte)'m'];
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
                    "Test",
                    "0.2.0",
                    "1",
                    "ws://127.0.0.1:7880",
                    "root",
                    1,
                    RetentionPolicy: new RetentionPolicyInfo(2592000, 604800, 7776000)));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/channels")
            {
                return JsonResp(HttpStatusCode.OK, new ChannelsResponse(
                [
                    new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-25T00:00:00Z"),
                ]));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/presence")
            {
                return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            }

            if (req.Method == HttpMethod.Post && path.EndsWith("/token", StringComparison.Ordinal))
            {
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    "ws://127.0.0.1:7880", TestJwt, "root", "mumbo-root", "alice", "Alice", "2099-01-01T00:00:00Z"));
            }

            if (req.Method == HttpMethod.Get && path == $"/api/v1/attachments/{ValidAttachmentId1}")
            {
                var ok = new HttpResponseMessage(HttpStatusCode.OK)
                {
                    Content = new ByteArrayContent(mp4),
                };
                ok.Content.Headers.ContentType = new MediaTypeHeaderValue("video/mp4");
                ok.Headers.TryAddWithoutValidation("X-Content-Type-Options", "nosniff");
                return ok;
            }

            if (req.Method == HttpMethod.Get && path == $"/api/v1/attachments/{ValidAttachmentId2}")
            {
                return ErrorResp(HttpStatusCode.Gone, "attachment_expired", "expired");
            }

            return new HttpResponseMessage(HttpStatusCode.NotFound);
        });

        using var http = new HttpClient(handler);
        var transport = new MockVoiceTransport();
        using var session = new MumboSessionStore(
            transport,
            clientFactory: url => new MumboApiClient(url, http),
            presencePollInterval: TimeSpan.FromSeconds(30));

        await session.ConnectAsync(new ServerBookmark("b1", "Local", "http://127.0.0.1:8080", "alice", "Alice"));
        Assert.Equal(7, session.ServerInfo?.RetentionPolicy?.AttachmentRetentionDays);

        await session.JoinChannelAsync("root");
        Assert.True(session.ShouldMuteLivePhotoByDefault(isHoverTriggered: false));

        string? videoPath = await session.LoadLiveVideoFileAsync(ValidAttachmentId1);
        Assert.NotNull(videoPath);
        Assert.True(File.Exists(videoPath));

        ToastMessage? toastBefore = session.LatestToast;
        await Assert.ThrowsAsync<MumboApiException>(() => session.LoadAttachmentBytesAsync(ValidAttachmentId2, AttachmentVariant.Thumb));
        Assert.Equal(OriginalDownloadStatus.Expired, session.GetOriginalDownloadState(ValidAttachmentId2).Status);
        Assert.Equal(toastBefore, session.LatestToast);

        AttachmentDownloadResult rangeExpired = await session.LoadLiveVideoRangeAsync(ValidAttachmentId2, "bytes=0-100");
        Assert.True(rangeExpired.IsExpired);
        Assert.Equal(toastBefore, session.LatestToast);

        await session.LeaveChannelAsync();
        Assert.False(File.Exists(videoPath));
    }

    [Fact]
    public async Task UploadPendingAttachmentAsync_EnforcesMutuallyExclusiveChannelAndDirectMessageTargets()
    {
        byte[] imageBytes = [0xFF, 0xD8, 0xFF, 0xD9];
        var uploads = new List<(string? ChannelId, string? RecipientIdentity)>();
        var sentMessages = new List<string>();
        int nextAtt = 1;

        using var handler = new StubHandler(async req =>
        {
            string path = req.RequestUri?.AbsolutePath ?? string.Empty;
            if (req.Method == HttpMethod.Get && path == "/healthz")
            {
                return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/server")
            {
                return JsonResp(HttpStatusCode.OK, new ServerInfo("Test", "0.2.0", "1", "ws://127.0.0.1:7880", "root", 2));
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
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    "ws://127.0.0.1:7880", TestJwt, "root", "mumbo-root", "alice", "Alice", "2099-01-01T00:00:00Z"));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/attachments")
            {
                string? chan = null;
                string? recipient = null;
                var multipart = Assert.IsType<MultipartFormDataContent>(req.Content);
                foreach (HttpContent part in multipart)
                {
                    string? fieldName = part.Headers.ContentDisposition?.Name?.Trim('"');
                    if (fieldName == "channel_id")
                    {
                        chan = await part.ReadAsStringAsync();
                    }
                    else if (fieldName == "recipient_identity")
                    {
                        recipient = await part.ReadAsStringAsync();
                    }
                }

                uploads.Add((chan, recipient));
                string attId = MakeId(nextAtt++);
                return JsonResp(HttpStatusCode.Created, MakeAttachment(attId));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/channels/root/messages")
            {
                sentMessages.Add(path);
                return JsonResp(HttpStatusCode.Created, new MessageMutationResponse(
                    new MessageDto(
                        Id: "msg-chan",
                        Seq: 1,
                        ClientMsgId: "11111111-1111-1111-1111-111111111111",
                        Scope: "channel",
                        SenderIdentity: "alice",
                        Body: "",
                        Format: "plain",
                        CreatedAt: "2026-12-25T00:00:00Z",
                        ChannelId: "root",
                        SenderDisplayName: "Alice",
                        AttachmentIds: [MakeId(1)]),
                    Deduplicated: false));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/direct-messages/bob")
            {
                sentMessages.Add(path);
                return JsonResp(HttpStatusCode.Created, new MessageMutationResponse(
                    new MessageDto(
                        Id: "msg-dm",
                        Seq: 2,
                        ClientMsgId: "22222222-2222-2222-2222-222222222222",
                        Scope: "direct",
                        SenderIdentity: "alice",
                        RecipientIdentity: "bob",
                        Body: "",
                        Format: "plain",
                        CreatedAt: "2026-12-25T00:00:00Z",
                        SenderDisplayName: "Alice",
                        AttachmentIds: [MakeId(2)]),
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

        await session.ConnectAsync(new ServerBookmark("b1", "Local", "http://127.0.0.1:8080", "alice", "Alice"));
        await session.JoinChannelAsync("root");

        // Channel upload sends channel_id only.
        AttachmentResponse channelUploaded = await session.UploadPendingAttachmentAsync(
            imageBytes, "image/jpeg", "chan.jpg", channelId: "root");
        Assert.True(await session.SendChatMessageAsync("root", "", [channelUploaded.Id]));

        // Direct message upload sends recipient_identity only.
        AttachmentResponse dmUploaded = await session.UploadPendingAttachmentAsync(
            imageBytes, "image/jpeg", "dm.jpg", recipientIdentity: "bob");
        Assert.True(await session.SendDirectMessageAsync("bob", "", [dmUploaded.Id]));

        // Implicit target when DM conversation is focused sends recipient_identity only.
        session.OpenDirectConversation("carol");
        _ = await session.UploadPendingAttachmentAsync(imageBytes, "image/jpeg", "implicit-dm.jpg");

        // Passing both channelId and recipientIdentity throws and sends no HTTP request.
        await Assert.ThrowsAsync<ArgumentException>(() =>
            session.UploadPendingAttachmentAsync(
                imageBytes, "image/jpeg", "both.jpg", channelId: "root", recipientIdentity: "bob"));

        Assert.Equal(3, uploads.Count);
        Assert.Equal(("root", null), uploads[0]);
        Assert.Equal((null, "bob"), uploads[1]);
        Assert.Equal((null, "carol"), uploads[2]);
        Assert.Equal(["/api/v1/channels/root/messages", "/api/v1/direct-messages/bob"], sentMessages);
    }

    [Fact]
    public async Task UploadPendingAttachmentAsync_BindsTargetAcrossConversationSwitchAndBlocksCrossSend()
    {
        byte[] imageBytes = [0xFF, 0xD8, 0xFF, 0xD9];
        var uploads = new List<(string? ChannelId, string? RecipientIdentity)>();
        var sentMessages = new List<string>();
        var uploadStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        var releaseUpload = new TaskCompletionSource<HttpResponseMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        bool gateNextUpload = true;
        int nextAtt = 11;

        using var handler = new StubHandler(async req =>
        {
            string path = req.RequestUri?.AbsolutePath ?? string.Empty;
            if (req.Method == HttpMethod.Get && path == "/healthz")
            {
                return JsonResp(HttpStatusCode.OK, new HealthResponse("ok"));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/server")
            {
                return JsonResp(HttpStatusCode.OK, new ServerInfo("Test", "0.2.0", "1", "ws://127.0.0.1:7880", "root", 2));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/channels")
            {
                return JsonResp(HttpStatusCode.OK, new ChannelsResponse(
                [
                    new Channel("root", null, "Root", "", 0, 0, "mumbo-root", "2026-12-25T00:00:00Z"),
                ]));
            }

            if (req.Method == HttpMethod.Get && path == "/api/v1/presence")
            {
                return JsonResp(HttpStatusCode.OK, new PresenceResponse([]));
            }

            if (req.Method == HttpMethod.Post && path.EndsWith("/token", StringComparison.Ordinal))
            {
                return JsonResp(HttpStatusCode.OK, new JoinTokenResponse(
                    "ws://127.0.0.1:7880", TestJwt, "root", "mumbo-root", "alice", "Alice", "2099-01-01T00:00:00Z"));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/attachments")
            {
                string? chan = null;
                string? recipient = null;
                var multipart = Assert.IsType<MultipartFormDataContent>(req.Content);
                foreach (HttpContent part in multipart)
                {
                    string? fieldName = part.Headers.ContentDisposition?.Name?.Trim('"');
                    if (fieldName == "channel_id")
                    {
                        chan = await part.ReadAsStringAsync();
                    }
                    else if (fieldName == "recipient_identity")
                    {
                        recipient = await part.ReadAsStringAsync();
                    }
                }

                uploads.Add((chan, recipient));
                if (gateNextUpload)
                {
                    gateNextUpload = false;
                    uploadStarted.TrySetResult();
                    return await releaseUpload.Task;
                }

                return JsonResp(HttpStatusCode.Created, MakeAttachment(MakeId(nextAtt++)));
            }

            if (req.Method == HttpMethod.Post && path.StartsWith("/api/v1/direct-messages/", StringComparison.Ordinal))
            {
                sentMessages.Add(path);
                string peer = path["/api/v1/direct-messages/".Length..];
                return JsonResp(HttpStatusCode.Created, new MessageMutationResponse(
                    new MessageDto(
                        Id: $"msg-{peer}",
                        Seq: 1,
                        ClientMsgId: "33333333-3333-3333-3333-333333333333",
                        Scope: "direct",
                        SenderIdentity: "alice",
                        RecipientIdentity: peer,
                        Body: "",
                        Format: "plain",
                        CreatedAt: "2026-12-25T00:00:00Z",
                        SenderDisplayName: "Alice",
                        AttachmentIds: [MakeId(10)]),
                    Deduplicated: false));
            }

            if (req.Method == HttpMethod.Post && path == "/api/v1/channels/root/messages")
            {
                sentMessages.Add(path);
                return JsonResp(HttpStatusCode.Created, new MessageMutationResponse(
                    new MessageDto(
                        Id: "msg-chan",
                        Seq: 2,
                        ClientMsgId: "44444444-4444-4444-4444-444444444444",
                        Scope: "channel",
                        SenderIdentity: "alice",
                        Body: "",
                        Format: "plain",
                        CreatedAt: "2026-12-25T00:00:00Z",
                        ChannelId: "root",
                        SenderDisplayName: "Alice",
                        AttachmentIds: [MakeId(11)]),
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

        await session.ConnectAsync(new ServerBookmark("b1", "Local", "http://127.0.0.1:8080", "alice", "Alice"));
        await session.JoinChannelAsync("root");

        // 1. In-flight DM upload for bob keeps target=bob even after switching to carol.
        session.OpenDirectConversation("bob");
        Task<AttachmentResponse> bobUploadTask = session.UploadPendingAttachmentAsync(
            imageBytes, "image/jpeg", "bob.jpg", recipientIdentity: "bob");
        await uploadStarted.Task;

        session.OpenDirectConversation("carol");
        releaseUpload.SetResult(JsonResp(HttpStatusCode.Created, MakeAttachment(MakeId(10))));
        AttachmentResponse bobUploaded = await bobUploadTask;

        Assert.Equal((null, "bob"), uploads[0]);
        // Must not be sent to carol or to channel root.
        Assert.False(await session.SendDirectMessageAsync("carol", "", [bobUploaded.Id]));
        Assert.False(await session.SendChatMessageAsync("root", "", [bobUploaded.Id]));
        Assert.Empty(sentMessages);

        // Sending to its bound target bob still succeeds.
        session.OpenDirectConversation("bob");
        Assert.True(await session.SendDirectMessageAsync("bob", "", [bobUploaded.Id]));
        Assert.Equal(["/api/v1/direct-messages/bob"], sentMessages);

        // 2. Channel-bound upload cannot be sent in a DM.
        session.CloseDirectConversation();
        AttachmentResponse rootUploaded = await session.UploadPendingAttachmentAsync(
            imageBytes, "image/jpeg", "root.jpg", channelId: "root");
        Assert.Equal(("root", null), uploads[1]);

        session.OpenDirectConversation("bob");
        Assert.False(await session.SendDirectMessageAsync("bob", "", [rootUploaded.Id]));
        Assert.Equal(["/api/v1/direct-messages/bob"], sentMessages);

        // 3. Stale upload finishing after LeaveChannelAsync does not repopulate metadata.
        uploadStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
        releaseUpload = new TaskCompletionSource<HttpResponseMessage>(TaskCreationOptions.RunContinuationsAsynchronously);
        gateNextUpload = true;
        Task<AttachmentResponse> staleTask = session.UploadPendingAttachmentAsync(
            imageBytes, "image/jpeg", "stale.jpg", recipientIdentity: "bob");
        await uploadStarted.Task;

        await session.LeaveChannelAsync();
        releaseUpload.SetResult(JsonResp(HttpStatusCode.Created, MakeAttachment(MakeId(12))));
        _ = await staleTask;
        Assert.Null(session.GetAttachmentMetadata(MakeId(12)));
    }

    [Fact]
    public void FormatAttachmentUploadFailureMessage_MapsErrorsWithoutLeakingSecretsOrPaths()
    {
        const string winPath = @"C:\Users\alice\private\photo.png";
        const string posixPath = "/Users/alice/private/photo.png";
        const string dmBody = "secret direct message body";
        string rawDetails = $"{winPath} {posixPath} {TestJwt} {dmBody}";

        string[] messages =
        [
            MumboSessionStore.FormatAttachmentUploadFailureMessage(new TimeoutException(rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(new TaskCanceledException(rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(
                new MumboApiException(HttpStatusCode.Unauthorized, "unauthorized", rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(
                new MumboApiException(HttpStatusCode.Forbidden, "forbidden", rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(
                new MumboApiException(HttpStatusCode.Conflict, "direct_messages_disabled", rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(
                new MumboApiException(HttpStatusCode.Conflict, "e2ee_attachment_plaintext_forbidden", rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(
                new MumboApiException(HttpStatusCode.Conflict, "attachment_scope_conflict", rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(
                new MumboApiException(HttpStatusCode.Conflict, "attachment_scope_mismatch", rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(
                new MumboApiException(HttpStatusCode.RequestEntityTooLarge, "payload_too_large", rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(
                new MumboApiException(HttpStatusCode.UnsupportedMediaType, "unsupported_media_type", rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(
                new MumboApiException(HttpStatusCode.TooManyRequests, "rate_limited", rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(
                new MumboApiException(HttpStatusCode.InternalServerError, "server_error", rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(new HttpRequestException(rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(new InvalidDataException(rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(new UnauthorizedAccessException(rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(new IOException(rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(new InvalidOperationException(rawDetails)),
            MumboSessionStore.FormatAttachmentUploadFailureMessage(new ArgumentException(rawDetails)),
        ];

        Assert.Contains("expired", messages[2], StringComparison.OrdinalIgnoreCase);
        Assert.Contains("Direct messages are disabled", messages[4], StringComparison.OrdinalIgnoreCase);
        Assert.Contains("encrypted channel", messages[5], StringComparison.OrdinalIgnoreCase);
        Assert.Contains("current conversation", messages[6], StringComparison.OrdinalIgnoreCase);
        Assert.Contains("current conversation", messages[7], StringComparison.OrdinalIgnoreCase);
        Assert.Contains("upload limit", messages[8], StringComparison.OrdinalIgnoreCase);
        Assert.Contains("PNG, JPEG, GIF, and WebP", messages[9], StringComparison.OrdinalIgnoreCase);
        Assert.Contains("500", messages[11], StringComparison.OrdinalIgnoreCase);

        foreach (string msg in messages)
        {
            Assert.False(string.IsNullOrWhiteSpace(msg));
            Assert.DoesNotContain(winPath, msg);
            Assert.DoesNotContain(posixPath, msg);
            Assert.DoesNotContain(TestJwt, msg);
            Assert.DoesNotContain(dmBody, msg);
        }
    }

    [Fact]
    public async Task EagerOriginalDownloads_ReadyObserverSeesAtomicTrackingInvariants()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            using var cache = new MumboAttachmentCache(
                maxTotalBytes: 1024 * 1024,
                maxEntries: 32,
                maxDiskBytes: 1024 * 1024,
                maxDiskEntries: 32,
                maxConcurrentEagerDownloads: 2,
                diskCacheBaseDirectory: tempDir);

            byte[] validPng = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 1, 2, 3, 4];
            string[] ids = Enumerable.Range(1, 4).Select(MakeId).ToArray();
            var started = ids.ToDictionary(
                id => id,
                _ => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously),
                StringComparer.Ordinal);
            var release = ids.ToDictionary(
                id => id,
                _ => new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously),
                StringComparer.Ordinal);
            var readySnapshots = new System.Collections.Concurrent.ConcurrentDictionary<string, (int Active, int Queued, bool SelfReady)>(
                StringComparer.Ordinal);
            var readySignaled = ids.ToDictionary(
                id => id,
                _ => new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously),
                StringComparer.Ordinal);
            var eventSnapshots = new System.Collections.Concurrent.ConcurrentDictionary<string, (int Active, int Queued)>(
                StringComparer.Ordinal);
            var promotedStatesAtReady = new System.Collections.Concurrent.ConcurrentDictionary<string, OriginalDownloadStatus>(
                StringComparer.Ordinal);
            Exception? lockProbeError = null;

            cache.OriginalDownloadStateChanged += (_, args) =>
            {
                if (args.State.Status == OriginalDownloadStatus.Ready)
                {
                    eventSnapshots[args.AttachmentId] = (cache.EagerActiveCount, cache.EagerQueuedCount);
                }
            };

            using IDisposable sub = cache.SubscribeOriginalStateChanges((id, state) =>
            {
                if (state.Status != OriginalDownloadStatus.Ready)
                {
                    return;
                }

                int observedActive = cache.EagerActiveCount;
                int observedQueued = cache.EagerQueuedCount;
                bool selfReady = cache.GetOriginalDownloadState(id).IsReady;
                readySnapshots[id] = (observedActive, observedQueued, selfReady);

                if (id == ids[0])
                {
                    promotedStatesAtReady[ids[2]] = cache.GetOriginalDownloadState(ids[2]).Status;
                }
                else if (id == ids[1])
                {
                    promotedStatesAtReady[ids[3]] = cache.GetOriginalDownloadState(ids[3]).Status;
                }

                Task probe = Task.Run(() =>
                {
                    _ = cache.EagerActiveCount;
                    _ = cache.EagerQueuedCount;
                    _ = cache.GetOriginalDownloadState(id);
                });
                if (!probe.Wait(TimeSpan.FromSeconds(2)))
                {
                    lockProbeError = new InvalidOperationException("Deadlock detected: Ready observer invoked while holding cache lock.");
                }

                readySignaled[id].TrySetResult();
            });

            cache.EnqueueEagerOriginalDownloads(
                ids,
                async (id, ct) =>
                {
                    started[id].TrySetResult();
                    return await release[id].Task.WaitAsync(ct);
                });

            await Task.WhenAll(started[ids[0]].Task, started[ids[1]].Task);
            Assert.Equal(2, cache.EagerActiveCount);
            Assert.Equal(2, cache.EagerQueuedCount);

            // Completing id0 atomically removes id0 from _activeEager and promotes id2 from queue.
            release[ids[0]].SetResult(validPng);
            await readySignaled[ids[0]].Task.WaitAsync(TimeSpan.FromSeconds(3));
            await started[ids[2]].Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert.Equal((2, 1, true), readySnapshots[ids[0]]);
            Assert.Equal((2, 1), eventSnapshots[ids[0]]);
            Assert.Equal(OriginalDownloadStatus.Downloading, promotedStatesAtReady[ids[2]]);

            // Completing id1 atomically removes id1 and promotes id3.
            release[ids[1]].SetResult(validPng);
            await readySignaled[ids[1]].Task.WaitAsync(TimeSpan.FromSeconds(3));
            await started[ids[3]].Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert.Equal((2, 0, true), readySnapshots[ids[1]]);
            Assert.Equal((2, 0), eventSnapshots[ids[1]]);
            Assert.Equal(OriginalDownloadStatus.Downloading, promotedStatesAtReady[ids[3]]);

            // Completing id2 leaves only id3 active and queue empty.
            release[ids[2]].SetResult(validPng);
            await readySignaled[ids[2]].Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert.Equal((1, 0, true), readySnapshots[ids[2]]);
            Assert.Equal((1, 0), eventSnapshots[ids[2]]);

            // Completing final item id3 exposes Active == 0 and Queued == 0 inside the Ready callback itself.
            release[ids[3]].SetResult(validPng);
            await readySignaled[ids[3]].Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert.Equal((0, 0, true), readySnapshots[ids[3]]);
            Assert.Equal((0, 0), eventSnapshots[ids[3]]);

            Assert.Equal(0, cache.EagerActiveCount);
            Assert.Equal(0, cache.EagerQueuedCount);
            Assert.Null(lockProbeError);
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }

    [Fact]
    public async Task EagerOriginalDownloads_Expired410ObserverSeesAtomicTrackingInvariants()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            using var cache = new MumboAttachmentCache(
                maxConcurrentEagerDownloads: 1,
                diskCacheBaseDirectory: tempDir);

            byte[] validPng = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 9, 8];
            var id1Started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseId1 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var id2Started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseId2 = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
            var id3Started = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseId3 = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);

            var snapshots = new System.Collections.Concurrent.ConcurrentDictionary<string, (OriginalDownloadStatus Status, int Active, int Queued)>(
                StringComparer.Ordinal);
            var signaled = new System.Collections.Concurrent.ConcurrentDictionary<string, TaskCompletionSource>(
                StringComparer.Ordinal);
            signaled[ValidAttachmentId1] = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            signaled[ValidAttachmentId2] = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            signaled[ValidAttachmentId3] = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            OriginalDownloadStatus? id2StatusOnId1Expired = null;
            Exception? lockProbeError = null;

            using IDisposable sub = cache.SubscribeOriginalStateChanges((id, state) =>
            {
                if (state.Status is not (OriginalDownloadStatus.Expired or OriginalDownloadStatus.Ready))
                {
                    return;
                }

                snapshots[id] = (state.Status, cache.EagerActiveCount, cache.EagerQueuedCount);
                if (id == ValidAttachmentId1 && state.Status == OriginalDownloadStatus.Expired)
                {
                    id2StatusOnId1Expired = cache.GetOriginalDownloadState(ValidAttachmentId2).Status;
                }

                Task probe = Task.Run(() =>
                {
                    _ = cache.EagerActiveCount;
                    _ = cache.EagerQueuedCount;
                    _ = cache.GetOriginalDownloadState(id);
                });
                if (!probe.Wait(TimeSpan.FromSeconds(2)))
                {
                    lockProbeError = new InvalidOperationException("Deadlock detected: Expired/Ready observer invoked while holding cache lock.");
                }

                signaled[id].TrySetResult();
            });

            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId1, ValidAttachmentId2],
                async (id, ct) =>
                {
                    if (id == ValidAttachmentId1)
                    {
                        id1Started.TrySetResult();
                        await releaseId1.Task.WaitAsync(ct);
                        throw new MumboApiException(HttpStatusCode.Gone, "attachment_expired", "expired");
                    }

                    id2Started.TrySetResult();
                    return await releaseId2.Task.WaitAsync(ct);
                });

            await id1Started.Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert.Equal(1, cache.EagerActiveCount);
            Assert.Equal(1, cache.EagerQueuedCount);

            // HTTP 410 on id1 must atomically mark id1 Expired, remove it from _activeEager, and promote id2.
            releaseId1.SetResult();
            await signaled[ValidAttachmentId1].Task.WaitAsync(TimeSpan.FromSeconds(3));
            await id2Started.Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert.Equal((OriginalDownloadStatus.Expired, 1, 0), snapshots[ValidAttachmentId1]);
            Assert.Equal(OriginalDownloadStatus.Downloading, id2StatusOnId1Expired);

            releaseId2.SetResult(validPng);
            await signaled[ValidAttachmentId2].Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert.Equal((OriginalDownloadStatus.Ready, 0, 0), snapshots[ValidAttachmentId2]);

            // Sole HTTP 410 with empty queue must expose Active == 0 and Queued == 0 inside the Expired callback.
            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId3],
                async (_, ct) =>
                {
                    id3Started.TrySetResult();
                    await releaseId3.Task.WaitAsync(ct);
                    throw new MumboApiException(HttpStatusCode.Gone, "attachment_expired", "expired");
                });

            await id3Started.Task.WaitAsync(TimeSpan.FromSeconds(3));
            releaseId3.SetResult();
            await signaled[ValidAttachmentId3].Task.WaitAsync(TimeSpan.FromSeconds(3));
            Assert.Equal((OriginalDownloadStatus.Expired, 0, 0), snapshots[ValidAttachmentId3]);
            Assert.Equal(0, cache.EagerActiveCount);
            Assert.Equal(0, cache.EagerQueuedCount);
            Assert.Null(lockProbeError);
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }

    [Fact]
    public async Task EagerOriginalDownloads_StaleEpoch410_NeverMarksNewEpochExpired()
    {
        string tempDir = CreateTempBaseDir();
        try
        {
            using var cache = new MumboAttachmentCache(diskCacheBaseDirectory: tempDir);
            var oldStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseOld = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var newStarted = new TaskCompletionSource(TaskCreationOptions.RunContinuationsAsynchronously);
            var releaseNew = new TaskCompletionSource<byte[]>(TaskCreationOptions.RunContinuationsAsynchronously);
            byte[] validPng = [0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A, 4, 5, 6];
            int observedExpired = 0;

            using IDisposable sub = cache.SubscribeOriginalStateChanges((id, state) =>
            {
                if (id == ValidAttachmentId1 && state.Status == OriginalDownloadStatus.Expired)
                {
                    Interlocked.Increment(ref observedExpired);
                }
            });

            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId1],
                async (_, _) =>
                {
                    oldStarted.TrySetResult();
                    await releaseOld.Task;
                    throw new MumboApiException(HttpStatusCode.Gone, "attachment_expired", "expired");
                });

            await oldStarted.Task.WaitAsync(TimeSpan.FromSeconds(3));
            cache.ClearForChannelSwitch();

            cache.EnqueueEagerOriginalDownloads(
                [ValidAttachmentId1],
                async (_, ct) =>
                {
                    newStarted.TrySetResult();
                    return await releaseNew.Task.WaitAsync(ct);
                });

            await newStarted.Task.WaitAsync(TimeSpan.FromSeconds(3));

            // Stale epoch hits 410 Gone after epoch switch; must not expire or remove new epoch entry.
            releaseOld.SetResult();
            await Task.Delay(50);

            Assert.Equal(0, Volatile.Read(ref observedExpired));
            Assert.Equal(OriginalDownloadStatus.Downloading, cache.GetOriginalDownloadState(ValidAttachmentId1).Status);
            Assert.Equal(1, cache.EagerActiveCount);

            releaseNew.SetResult(validPng);
            await WaitUntilAsync(() => cache.GetOriginalDownloadState(ValidAttachmentId1).IsReady);
            Assert.Equal(0, Volatile.Read(ref observedExpired));
            Assert.Equal(0, cache.EagerActiveCount);
            Assert.Equal(0, cache.EagerQueuedCount);
        }
        finally
        {
            TryDeleteDir(tempDir);
        }
    }
}
