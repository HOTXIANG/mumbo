import assert from "node:assert/strict";
import { test } from "node:test";

import {
  ALLOWED_LIVE_VIDEO_MIME_TYPES,
  ATTACHMENT_UPLOAD_LIMITS,
  BoundedAttachmentObjectUrlCache,
  DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS,
  EagerOriginalDownloadQueue,
  LiveKitWebVoiceTransport,
  MAX_LIVE_VIDEO_BYTES,
  MAX_LIVE_VIDEO_DURATION_MS,
  MumboAPIClient,
  MumboAPIError,
  buildAttachmentCacheKey,
  buildJpegQualitySchedule,
  clampGalleryZoom,
  collectNewestFirstAttachmentIds,
  compressImageBlob,
  computeScaledDimensions,
  detectAnimatedGif,
  evaluateQuickLookOpenGate,
  formatAttachmentBytes,
  formatAttachmentDimensions,
  formatOriginalDownloadAriaLabel,
  formatRetentionDuration,
  getExpiredMediaCopy,
  isAllowedAttachmentMimeType,
  isAllowedLiveVideoMimeType,
  isAttachmentExpiredError,
  isHdrAttachment,
  isLivePhotoAttachment,
  isValidAttachmentId,
  redactSecretsFromError,
  resolveLivePhotoAudioPolicy,
  sanitizeOriginalDownloadError,
  sanitizeUploadFilename,
  selectCompressionPlan,
  stepGalleryIndex,
  validateAttachmentIds,
} from "../src/index.ts";
import type {
  Attachment,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  LiveKitTextStreamReaderLike,
} from "../src/index.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";

const ATT_1 = "att_0123456789abcdef0123456789abcdef";
const ATT_2 = "att_fedcba9876543210fedcba9876543210";
const ATT_3 = "att_aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa";

function makeAttachment(id: string): Attachment {
  return {
    id,
    mime_type: "image/jpeg",
    width: 1600,
    height: 1000,
    size_bytes: 1_400_000,
    url: `/api/v1/attachments/${id}`,
    thumb_url: `/api/v1/attachments/${id}?variant=thumb`,
    created_at: "2026-12-25T00:00:00Z",
  };
}

function makeGifBytes(frameCount: number, width = 64, height = 48): Uint8Array<ArrayBuffer> {
  const bytes: number[] = [
    // GIF89a header
    0x47, 0x49, 0x46, 0x38, 0x39, 0x61,
    // Width & height LE
    width & 0xff, (width >> 8) & 0xff,
    height & 0xff, (height >> 8) & 0xff,
    // Packed (no GCT), bg index, aspect
    0x00, 0x00, 0x00,
  ];
  for (let i = 0; i < frameCount; i += 1) {
    // Image descriptor (0x2C) + 9 header bytes + LZW min code + 1 subblock + terminator
    bytes.push(0x2c, 0, 0, 0, 0, 1, 0, 1, 0, 0, 2, 1, 0x44, 0x00);
  }
  bytes.push(0x3b); // Trailer
  return new Uint8Array(bytes);
}

test("isValidAttachmentId and validateAttachmentIds enforce format, dedupe, and cap at 10", () => {
  assert.equal(isValidAttachmentId(ATT_1), true);
  assert.equal(isValidAttachmentId("att_short"), false);
  assert.equal(isValidAttachmentId("att_0123456789ABCDEF0123456789abcdef"), false);
  assert.equal(isValidAttachmentId(` ${ATT_1}`), false);
  assert.equal(isValidAttachmentId("../att_0123456789abcdef0123456789abcdef"), false);

  const twelveValid = Array.from({ length: 12 }, (_, idx) => {
    const hex = idx.toString(16).padStart(32, "0");
    return `att_${hex}`;
  });
  const validated = validateAttachmentIds([
    ATT_1,
    "not-valid",
    ATT_1,
    ATT_2,
    ...twelveValid,
  ]);
  assert.equal(validated.length, ATTACHMENT_UPLOAD_LIMITS.maxAttachmentsPerMessage);
  assert.equal(validated[0], ATT_1);
  assert.equal(validated[1], ATT_2);
  assert.equal(new Set(validated).size, 10);
});

test("sanitizeUploadFilename strips path traversal, control chars, quotes, and unsafe extensions", () => {
  assert.equal(sanitizeUploadFilename("../../../etc/passwd.png"), "passwd.png");
  assert.equal(sanitizeUploadFilename('C:\\tmp\\bad"name\r\n.webp'), "bad_name.webp");
  assert.equal(sanitizeUploadFilename("vector.svg", "jpg"), "vector.jpg");
  assert.equal(sanitizeUploadFilename("page.html", "png"), "page.png");
  assert.equal(sanitizeUploadFilename(""), "image.jpg");
  assert.equal(sanitizeUploadFilename("...png"), "image.png");
  const longName = `${"a".repeat(160)}.jpeg`;
  const sanitized = sanitizeUploadFilename(longName);
  assert.ok(sanitized.endsWith(".jpeg"));
  assert.ok(sanitized.length <= 102);
});

test("isAllowedAttachmentMimeType strictly rejects SVG and HTML", () => {
  assert.equal(isAllowedAttachmentMimeType("image/png"), true);
  assert.equal(isAllowedAttachmentMimeType("IMAGE/JPEG; charset=utf-8"), true);
  assert.equal(isAllowedAttachmentMimeType("image/webp"), true);
  assert.equal(isAllowedAttachmentMimeType("image/gif"), true);
  assert.equal(isAllowedAttachmentMimeType("image/svg+xml"), false);
  assert.equal(isAllowedAttachmentMimeType("text/html"), false);
  assert.equal(isAllowedAttachmentMimeType("application/octet-stream"), false);
});

test("computeScaledDimensions preserves aspect ratio without upscaling", () => {
  assert.deepEqual(computeScaledDimensions(800, 600, 2048), { width: 800, height: 600 });
  assert.deepEqual(computeScaledDimensions(4096, 2048, 2048), { width: 2048, height: 1024 });
  assert.deepEqual(computeScaledDimensions(1000, 4000, 2048), { width: 512, height: 2048 });
  assert.deepEqual(computeScaledDimensions(0, -10, 2048), { width: 1, height: 1 });
});

test("detectAnimatedGif and selectCompressionPlan match Apple MumboImageCompressor policy", () => {
  assert.equal(detectAnimatedGif(makeGifBytes(1)), false);
  assert.equal(detectAnimatedGif(makeGifBytes(2)), true);
  assert.equal(detectAnimatedGif(new Uint8Array([1, 2, 3])), false);

  assert.deepEqual(buildJpegQualitySchedule(0.82), [0.82, 0.67, 0.52, 0.37]);

  const animatedPassthrough = selectCompressionPlan("image/gif", 500_000, true);
  assert.equal(animatedPassthrough.mode, "passthrough");
  assert.equal(animatedPassthrough.outputMimeType, "image/gif");

  const animatedTooBig = selectCompressionPlan(
    "image/gif",
    ATTACHMENT_UPLOAD_LIMITS.maxUploadBytes + 1,
    true,
  );
  assert.equal(animatedTooBig.mode, "reencode_jpeg");

  const staticGif = selectCompressionPlan("image/gif", 10_000, false);
  assert.equal(staticGif.mode, "reencode_jpeg");

  assert.throws(() => selectCompressionPlan("image/svg+xml", 100, false));
});

test("compressImageBlob supports animated GIF passthrough and JPEG quality step-down", async () => {
  const animBytes = makeGifBytes(2, 120, 80);
  const animBlob = new Blob([animBytes], { type: "image/gif" });
  const animResult = await compressImageBlob(animBlob, "party.gif");
  assert.equal(animResult.mimeType, "image/gif");
  assert.equal(animResult.filename, "party.gif");
  assert.equal(animResult.width, 120);
  assert.equal(animResult.height, 80);

  const qualitiesSeen: number[] = [];
  let closed = false;
  const jpegResult = await compressImageBlob(
    new Blob([new Uint8Array(64)], { type: "image/png" }),
    "../photo.png",
    { maxUploadBytes: 500, maxImageDimension: 2048, defaultJpegQuality: 0.82 },
    {
      createImageBitmap: async () => ({
        width: 4000,
        height: 2000,
        close: () => {
          closed = true;
        },
      }),
      encodeCanvasJpeg: async (_bitmap, w, h, q) => {
        assert.equal(w, 2048);
        assert.equal(h, 1024);
        qualitiesSeen.push(q);
        // Fail first attempt (> 500 bytes), succeed on second.
        const size = qualitiesSeen.length === 1 ? 800 : 320;
        return new Blob([new Uint8Array(size)], { type: "image/jpeg" });
      },
    },
  );
  assert.equal(closed, true);
  assert.deepEqual(qualitiesSeen, [0.82, 0.67]);
  assert.equal(jpegResult.mimeType, "image/jpeg");
  assert.equal(jpegResult.filename, "photo.jpg");
  assert.equal(jpegResult.blob.size, 320);

  await assert.rejects(() =>
    compressImageBlob(new Blob(["<svg/>"], { type: "image/svg+xml" }), "bad.svg"),
  );
});

test("BoundedAttachmentObjectUrlCache enforces LRU eviction, revocation, and scope isolation", () => {
  const revoked: string[] = [];
  const cache = new BoundedAttachmentObjectUrlCache({
    maxBytes: 100,
    maxEntries: 3,
    revokeObjectUrl: (url) => revoked.push(url),
  });

  const s1a = { serverUrl: "https://a.example/", identity: "alice", attachmentId: ATT_1, variant: "thumb" as const };
  const s1b = { serverUrl: "https://a.example", identity: "alice", attachmentId: ATT_2, variant: "thumb" as const };
  const s2a = { serverUrl: "https://a.example", identity: "bob", attachmentId: ATT_1, variant: "thumb" as const };
  const s3a = { serverUrl: "https://b.example", identity: "alice", attachmentId: ATT_1, variant: "thumb" as const };

  assert.notEqual(buildAttachmentCacheKey(s1a), buildAttachmentCacheKey(s2a));
  assert.notEqual(buildAttachmentCacheKey(s1a), buildAttachmentCacheKey(s3a));

  cache.set(s1a, { objectUrl: "blob:1", byteLength: 40, mimeType: "image/jpeg", eTag: '"e1"' });
  cache.set(s1b, { objectUrl: "blob:2", byteLength: 40, mimeType: "image/jpeg", eTag: '"e2"' });
  // Access s1a so s1b becomes LRU.
  assert.equal(cache.get(s1a)?.objectUrl, "blob:1");
  assert.equal(cache.getETag(s1a), '"e1"');

  // Inserting s2a (40 bytes) brings total to 120 > 100 -> evicts LRU s1b.
  cache.set(s2a, { objectUrl: "blob:3", byteLength: 40, mimeType: "image/jpeg" });
  assert.deepEqual(revoked, ["blob:2"]);
  assert.equal(cache.get(s1b), undefined);
  assert.equal(cache.get(s1a)?.objectUrl, "blob:1");
  assert.equal(cache.get(s2a)?.objectUrl, "blob:3");

  // Overwriting s1a revokes old URL.
  cache.set(s1a, { objectUrl: "blob:1-new", byteLength: 40, mimeType: "image/jpeg", eTag: '"e1-new"' });
  assert.deepEqual(revoked, ["blob:2", "blob:1"]);
  cache.touchETag(s1a, '"e1-304"');
  assert.equal(cache.getETag(s1a), '"e1-304"');

  // Scoped session clear revokes only Alice on server a.
  assert.equal(cache.clearForSession("https://a.example/", "alice"), 1);
  assert.deepEqual(revoked, ["blob:2", "blob:1", "blob:1-new"]);
  assert.equal(cache.get(s2a)?.objectUrl, "blob:3");

  // Clear all revokes remaining entries.
  assert.equal(cache.clearAll(), 1);
  assert.deepEqual(revoked, ["blob:2", "blob:1", "blob:1-new", "blob:3"]);
  assert.equal(cache.getStats().totalBytes, 0);
  assert.equal(cache.getStats().entries, 0);
});

test("gallery math and metadata formatting helpers", () => {
  assert.equal(stepGalleryIndex(0, -1, 3), 0);
  assert.equal(stepGalleryIndex(0, 1, 3), 1);
  assert.equal(stepGalleryIndex(2, 1, 3), 2);
  assert.equal(stepGalleryIndex(1, 5, 0), 0);

  assert.equal(clampGalleryZoom(0.2), 1.0);
  assert.equal(clampGalleryZoom(2.345), 2.35);
  assert.equal(clampGalleryZoom(9.0), 4.0);
  assert.equal(clampGalleryZoom(Number.NaN), 1.0);

  assert.equal(formatAttachmentBytes(512), "512 B");
  assert.equal(formatAttachmentBytes(32768), "32 KB");
  assert.equal(formatAttachmentBytes(1_468_006), "1.4 MB");
  assert.equal(formatAttachmentDimensions(1600, 1000), "1,600 × 1,000");

  const secret = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.signature";
  assert.equal(
    redactSecretsFromError(`Bad token ${secret} with Bearer abc.def.ghi`, [secret]),
    "Bad token [REDACTED] with Bearer [REDACTED]",
  );
});

test("MumboAPIClient uploadAttachment, downloadAttachment (304 ETag), and sendChannelMessage", async () => {
  const token = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.fakesig";
  const calls: Array<{ url: string; method: string; auth: string | null; ifNoneMatch: string | null; cache?: RequestCache; body: unknown }> = [];

  const mockFetch: typeof fetch = async (input, init) => {
    const url = String(input);
    const headers = new Headers(init?.headers);
    calls.push({
      url,
      method: init?.method ?? "GET",
      auth: headers.get("authorization"),
      ifNoneMatch: headers.get("if-none-match"),
      cache: init?.cache,
      body: init?.body,
    });

    if (url.endsWith("/api/v1/attachments") && init?.method === "POST") {
      return new Response(JSON.stringify(makeAttachment(ATT_1)), {
        status: 201,
        headers: { "Content-Type": "application/json" },
      });
    }
    if (url.includes(`/api/v1/attachments/${ATT_1}?variant=thumb`)) {
      if (headers.get("if-none-match") === '"etag-v1"') {
        return new Response(null, { status: 304, headers: { ETag: '"etag-v1"' } });
      }
      return new Response(new Uint8Array([1, 2, 3, 4]), {
        status: 200,
        headers: { "Content-Type": "image/jpeg", ETag: '"etag-v1"' },
      });
    }
    if (url.includes(`/api/v1/attachments/${ATT_2}`)) {
      return new Response(
        JSON.stringify({ error: { code: "unauthorized", message: `Invalid JWT ${token}` } }),
        { status: 401, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.endsWith("/api/v1/channels/lobby/messages") && init?.method === "POST") {
      return new Response(
        JSON.stringify({
          deduplicated: false,
          message: {
            id: "msg-server-1",
            seq: 1,
            client_msg_id: "11111111-1111-4111-8111-111111111111",
            scope: "channel",
            channel_id: "lobby",
            sender_identity: "alice",
            body: "",
            format: "plain",
            attachment_ids: [ATT_1],
            created_at: "2026-12-25T00:00:00Z",
          },
        }),
        { status: 201, headers: { "Content-Type": "application/json" } },
      );
    }
    return new Response("not found", { status: 404 });
  };

  const api = new MumboAPIClient("http://127.0.0.1:8080/", mockFetch);

  const uploaded = await api.uploadAttachment({
    file: new Blob([new Uint8Array([9, 8, 7])], { type: "image/jpeg" }),
    filename: "../pic.jpg",
    channelId: "lobby",
    token,
  });
  assert.equal(uploaded.id, ATT_1);
  assert.equal(calls[0].auth, `Bearer ${token}`);
  assert.ok(calls[0].body instanceof FormData);
  assert.equal((calls[0].body as FormData).get("channel_id"), "lobby");

  await assert.rejects(
    () =>
      api.uploadAttachment({
        file: new Blob(["<svg/>"], { type: "image/svg+xml" }),
        filename: "bad.svg",
        token,
      }),
    (err: unknown) => err instanceof MumboAPIError && err.status === 415,
  );

  const downloaded = await api.downloadAttachment(ATT_1, { token, variant: "thumb" });
  assert.equal(downloaded.status, "ok");
  assert.equal(downloaded.eTag, '"etag-v1"');
  assert.equal(downloaded.mimeType, "image/jpeg");
  assert.equal(downloaded.data.byteLength, 4);
  assert.equal(calls[1].url.includes(token), false);
  assert.equal(calls[1].auth, `Bearer ${token}`);
  assert.equal(calls[1].cache, "no-store");

  const notModified = await api.downloadAttachment(ATT_1, {
    token,
    variant: "thumb",
    ifNoneMatch: '"etag-v1"',
  });
  assert.equal(notModified.status, "not_modified");
  assert.equal(notModified.eTag, '"etag-v1"');
  assert.equal(calls[2].ifNoneMatch, '"etag-v1"');

  await assert.rejects(
    () => api.downloadAttachment(ATT_2, { token, variant: "original" }),
    (err: unknown) =>
      err instanceof MumboAPIError &&
      err.status === 401 &&
      !err.message.includes(token) &&
      err.message.includes("[REDACTED]"),
  );

  const msgRes = await api.sendChannelMessage(
    "lobby",
    {
      client_msg_id: "11111111-1111-4111-8111-111111111111",
      body: "",
      attachment_ids: [ATT_1, ATT_1, "bad-id"],
    },
    token,
  );
  assert.equal(msgRes.message.id, "msg-server-1");
  const sentJson = JSON.parse(String(calls[4].body)) as { attachment_ids: string[] };
  assert.deepEqual(sentJson.attachment_ids, [ATT_1]);
});

test("MumboWebClientController binds uploaded attachments, caches URLs, and revokes on leave/disconnect", async () => {
  const joinToken = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.join-secret";
  const sentMessages: Array<{ channelId: string; body: Record<string, unknown>; auth: string | null }> = [];
  const publishedTextStreams: Array<{ topic: string; text: string }> = [];
  const textHandlers = new Map<
    string,
    (reader: LiveKitTextStreamReaderLike, participant: { identity: string }) => void | Promise<void>
  >();
  let urlSeq = 1;
  const revokedUrls: string[] = [];
  let downloadHits = 0;

  const fakeRoom: LiveKitRoomLike = {
    localParticipant: {
      identity: "alice",
      setMicrophoneEnabled: async () => undefined,
      sendText: async (text, options) => {
        publishedTextStreams.push({ topic: options?.topic ?? "", text });
        return { id: "tx-1" };
      },
      sendFile: async () => ({ id: "file-1" }),
    },
    remoteParticipants: new Map(),
    connect: async () => undefined,
    disconnect: async () => undefined,
    registerTextStreamHandler: (topic, handler) => {
      textHandlers.set(topic, handler);
    },
    unregisterTextStreamHandler: (topic) => {
      textHandlers.delete(topic);
    },
    registerByteStreamHandler: () => undefined,
    unregisterByteStreamHandler: () => undefined,
    on: () => undefined,
    off: () => undefined,
  };

  const roomFactory: LiveKitRoomFactory = {
    createRoom: () => fakeRoom,
  };
  const transport = new LiveKitWebVoiceTransport({ roomFactory });

  const mockFetch: typeof fetch = async (input, init) => {
    const url = String(input);
    const headers = new Headers(init?.headers);
    if (url.endsWith("/healthz")) {
      return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    }
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Test Server",
          version: "1.0.0",
          protocol_version: "1",
          livekit_url: "ws://127.0.0.1:7880",
          root_channel_id: "root",
          channel_count: 1,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            {
              id: "root",
              parent_id: null,
              name: "Lobby",
              description: "",
              position: 0,
              max_users: 0,
              room_name: "mumbo-root",
              created_at: "2026-12-25T00:00:00Z",
            },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    }
    if (url.endsWith("/api/v1/channels/root/token")) {
      return new Response(
        JSON.stringify({
          url: "ws://127.0.0.1:7880",
          token: joinToken,
          channel_id: "root",
          room_name: "mumbo-root",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-25T01:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/attachments") && init?.method === "POST") {
      assert.equal(headers.get("authorization"), `Bearer ${joinToken}`);
      return new Response(JSON.stringify(makeAttachment(ATT_1)), { status: 201 });
    }
    if (url.includes(`/api/v1/attachments/${ATT_1}?variant=thumb`)) {
      downloadHits += 1;
      assert.equal(headers.get("authorization"), `Bearer ${joinToken}`);
      return new Response(new Uint8Array([1, 2, 3]), {
        status: 200,
        headers: { "Content-Type": "image/jpeg", ETag: '"t1"' },
      });
    }
    if (url.endsWith("/api/v1/channels/root/messages") && init?.method === "POST") {
      sentMessages.push({
        channelId: "root",
        body: JSON.parse(String(init.body)) as Record<string, unknown>,
        auth: headers.get("authorization"),
      });
      return new Response(
        JSON.stringify({
          deduplicated: false,
          message: {
            id: "srv-1",
            seq: 1,
            client_msg_id: "11111111-1111-4111-8111-111111111111",
            scope: "channel",
            channel_id: "root",
            sender_identity: "alice",
            body: "",
            format: "plain",
            attachment_ids: [ATT_1],
            created_at: "2026-12-25T00:00:00Z",
          },
        }),
        { status: 201 },
      );
    }
    return new Response("not found", { status: 404 });
  };

  const controller = new MumboWebClientController({
    transport,
    fetchImpl: mockFetch,
    createObjectUrl: () => `blob:test-${urlSeq++}`,
    revokeObjectUrl: (url) => revokedUrls.push(url),
  });

  try {
    controller.setServerUrl("http://127.0.0.1:8080");
    controller.setDisplayName("Alice");
    controller.setIdentity("alice");
    assert.equal(await controller.connectToServer(), true);
    assert.equal(await controller.joinChannel("root"), true);

    // Join token must never appear in serialized UI state.
    assert.equal(JSON.stringify(controller.getState()).includes(joinToken), false);

    // Upload an image and verify state tracking.
    const pending = await controller.uploadImageAttachment(
      "root",
      new Blob([new Uint8Array([1, 2, 3])], { type: "image/jpeg" }),
      "wave.jpg",
    );
    assert.ok(pending);
    assert.equal(pending.status, "uploaded");
    assert.equal(pending.attachment?.id, ATT_1);

    // Send image-only message (empty text body).
    await controller.sendChatMessage("");
    assert.equal(sentMessages.length, 1);
    assert.equal(sentMessages[0].auth, `Bearer ${joinToken}`);
    assert.deepEqual(sentMessages[0].body.attachment_ids, [ATT_1]);
    assert.equal(publishedTextStreams.length, 1);
    const streamPayload = JSON.parse(publishedTextStreams[0].text) as { attachment_ids?: string[] };
    assert.deepEqual(streamPayload.attachment_ids, [ATT_1]);
    // Pending strip cleared and its preview URL revoked after send.
    assert.equal(controller.getState().pendingAttachmentsByChannel.root, undefined);
    assert.ok(revokedUrls.includes("blob:test-1"));

    // Concurrent preview loads deduplicate and cache hit avoids re-fetching.
    const [u1, u2] = await Promise.all([
      controller.loadAttachmentPreviewUrl(ATT_1, "thumb"),
      controller.loadAttachmentPreviewUrl(ATT_1, "thumb"),
    ]);
    assert.equal(u1, "blob:test-2");
    assert.equal(u2, "blob:test-2");
    assert.equal(downloadHits, 1);
    assert.equal(await controller.loadAttachmentPreviewUrl(ATT_1, "thumb"), "blob:test-2");
    assert.equal(downloadHits, 1);

    // Incoming text stream validates attachment_ids and allows image-only messages.
    const handler = textHandlers.get("mumbo.text.chat");
    assert.ok(handler);
    await handler(
      {
        readAll: async () =>
          JSON.stringify({
            id: "peer-img-1",
            body: "",
            attachment_ids: [ATT_2, "invalid-id", ATT_2, ATT_3],
            sent_at: "2026-12-25T00:05:00Z",
          }),
      },
      { identity: "bob" },
    );
    const peerMsg = controller
      .getState()
      .messagesByChannel.root?.find((m) => m.id === "peer-img-1");
    assert.ok(peerMsg);
    assert.deepEqual(peerMsg.attachmentIds, [ATT_2, ATT_3]);

    // Leave channel clears token and revokes cached blob URL.
    await controller.leaveChannel();
    assert.ok(revokedUrls.includes("blob:test-2"));
    assert.equal(controller.getAttachmentCacheStats().entries, 0);
    assert.equal(await controller.loadAttachmentPreviewUrl(ATT_1, "thumb"), null);

    // Disconnect server also cleans up metadata cleanly.
    await controller.disconnectServer();
    assert.deepEqual(controller.getState().attachmentsById, {});
  } finally {
    controller.dispose();
  }
});

test("loadAttachmentPreviewUrl refetches fresh bytes when LRU evicts entry before 304 completes", async () => {
  const joinToken = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.evict-secret";
  let urlSeq = 1;
  const revokedUrls: string[] = [];
  let att1Calls = 0;
  let releaseAtt1Revalidate!: () => void;
  const att1RevalidateGate = new Promise<void>((resolve) => {
    releaseAtt1Revalidate = resolve;
  });

  const fakeRoom: LiveKitRoomLike = {
    localParticipant: { identity: "alice", setMicrophoneEnabled: async () => undefined },
    remoteParticipants: new Map(),
    connect: async () => undefined,
    disconnect: async () => undefined,
    on: () => undefined,
    off: () => undefined,
  };
  const transport = new LiveKitWebVoiceTransport({ roomFactory: { createRoom: () => fakeRoom } });

  const mockFetch: typeof fetch = async (input, init) => {
    const url = String(input);
    const headers = new Headers(init?.headers);
    if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Test",
          version: "1.0.0",
          protocol_version: "1",
          livekit_url: "ws://127.0.0.1:7880",
          root_channel_id: "root",
          channel_count: 1,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            {
              id: "root",
              parent_id: null,
              name: "Lobby",
              description: "",
              position: 0,
              max_users: 0,
              room_name: "mumbo-root",
              created_at: "2026-12-25T00:00:00Z",
            },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    if (url.endsWith("/api/v1/channels/root/token")) {
      return new Response(
        JSON.stringify({
          url: "ws://127.0.0.1:7880",
          token: joinToken,
          channel_id: "root",
          room_name: "mumbo-root",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-25T01:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.includes(`/api/v1/attachments/${ATT_1}?variant=thumb`)) {
      att1Calls += 1;
      if (att1Calls === 2 && headers.get("if-none-match") === '"e1"') {
        await att1RevalidateGate;
        return new Response(null, { status: 304, headers: { ETag: '"e1"' } });
      }
      return new Response(new Uint8Array([1, 2, 3, 4]), {
        status: 200,
        headers: { "Content-Type": "image/jpeg", ETag: '"e1"' },
      });
    }
    if (url.includes(`/api/v1/attachments/${ATT_2}?variant=thumb`)) {
      return new Response(new Uint8Array([5, 6, 7, 8]), {
        status: 200,
        headers: { "Content-Type": "image/jpeg", ETag: '"e2"' },
      });
    }
    return new Response("not found", { status: 404 });
  };

  const controller = new MumboWebClientController({
    transport,
    fetchImpl: mockFetch,
    attachmentCacheMaxEntries: 1,
    createObjectUrl: () => `blob:evict-${urlSeq++}`,
    revokeObjectUrl: (url) => revokedUrls.push(url),
  });

  try {
    controller.setServerUrl("http://127.0.0.1:8080");
    controller.setDisplayName("Alice");
    controller.setIdentity("alice");
    assert.equal(await controller.connectToServer(), true);
    assert.equal(await controller.joinChannel("root"), true);

    // 1. Prime cache with ATT_1 (blob:evict-1).
    const firstUrl = await controller.loadAttachmentPreviewUrl(ATT_1, "thumb");
    assert.equal(firstUrl, "blob:evict-1");

    // 2. Start conditional revalidation for ATT_1 (pauses awaiting 304).
    const revalidatePromise = controller.loadAttachmentPreviewUrl(ATT_1, "thumb", {
      forceRevalidate: true,
    });
    // Wait a tick so the fetch starts with If-None-Match: "e1".
    await new Promise((r) => setTimeout(r, 10));

    // 3. Load ATT_2, evicting and revoking ATT_1 (blob:evict-1) because maxEntries=1.
    const secondUrl = await controller.loadAttachmentPreviewUrl(ATT_2, "thumb");
    assert.equal(secondUrl, "blob:evict-2");
    assert.ok(revokedUrls.includes("blob:evict-1"));

    // 4. Release the 304 response for ATT_1; controller must NOT return revoked blob:evict-1.
    releaseAtt1Revalidate();
    const refetchedUrl = await revalidatePromise;
    assert.notEqual(refetchedUrl, "blob:evict-1");
    assert.equal(refetchedUrl, "blob:evict-3");
    assert.equal(att1Calls, 3);
  } finally {
    controller.dispose();
  }
});

// MARK: - Issue #556: Eager .original Pre-Download, Open Gate & Retry Tests

function makeTestAttachmentId(index: number): string {
  return `att_${index.toString(16).padStart(32, "0")}`;
}

test("EagerOriginalDownloadQueue enforces bounded concurrency (4), dedup, newest-first order, and front-of-queue retry", async () => {
  assert.equal(DEFAULT_MAX_CONCURRENT_EAGER_DOWNLOADS, 4);
  const ids = [1, 2, 3, 4, 5, 6].map(makeTestAttachmentId);
  const startedOrder: string[] = [];
  const resolvers = new Map<string, (url: string) => void>();
  const rejecters = new Map<string, (err: unknown) => void>();
  let inFlight = 0;
  let maxObservedInFlight = 0;
  const cached = new Map<string, string>();
  const observedChanges: Array<{ id: string; status: string; activeCountDuringNotify: number }> = [];

  const queue = new EagerOriginalDownloadQueue({
    getCachedUrl: (id) => cached.get(id) ?? null,
  });

  // Verify observers execute strictly outside mutation sections.
  queue.subscribe((change) => {
    observedChanges.push({
      id: change.attachmentId,
      status: change.state.status,
      activeCountDuringNotify: queue.activeCount,
    });
  });

  const loader = (id: string) =>
    new Promise<string>((resolve, reject) => {
      startedOrder.push(id);
      inFlight += 1;
      maxObservedInFlight = Math.max(maxObservedInFlight, inFlight);
      resolvers.set(id, (url) => {
        inFlight -= 1;
        cached.set(id, url);
        resolve(url);
      });
      rejecters.set(id, (err) => {
        inFlight -= 1;
        reject(err);
      });
    });

  // Enqueue with duplicates; should dedupe and start at most 4 concurrently.
  queue.enqueue([ids[0], ids[1], ids[0], ids[2], ids[3], ids[4], ids[5]], loader);
  assert.equal(maxObservedInFlight, 4);
  assert.equal(queue.activeCount, 4);
  assert.equal(queue.queuedCount, 2);
  assert.deepEqual(startedOrder, [ids[0], ids[1], ids[2], ids[3]]);

  // Re-enqueuing active/queued IDs is a no-op.
  queue.enqueue(ids, loader);
  assert.equal(startedOrder.length, 4);

  // Unhover MUST NEVER cancel eager downloads.
  queue.cancelHoverPrefetch(ids[0]);
  assert.equal(queue.activeCount, 4);
  assert.equal(queue.getState(ids[0]).status, "downloading");

  // Fail ids[0] with a secret-bearing timeout error -> sanitized & no auto-retry on passive enqueue.
  rejecters.get(ids[0])!(new Error("Request timed out with Bearer eyJhbGciOiJIUzI1NiJ9.a.b"));
  await new Promise((r) => setTimeout(r, 10));
  const failedState = queue.getState(ids[0]);
  assert.equal(failedState.status, "failed");
  if (failedState.status === "failed") {
    assert.equal(failedState.errorMessage, "Request timed out");
    assert.equal(failedState.errorMessage.includes("Bearer"), false);
  }
  assert.equal(startedOrder.length, 5);
  assert.equal(startedOrder[4], ids[4]); // Slot freed -> next queued item starts.

  // Passive re-enqueue MUST NOT infinitely auto-retry failed ids[0].
  queue.enqueue([ids[0]], loader);
  assert.equal(startedOrder.length, 5);
  assert.equal(queue.getState(ids[0]).status, "failed");

  // Explicit retry inserts failed ids[0] at the FRONT of the queue ahead of ids[5].
  queue.retry(ids[0], loader);
  assert.equal(queue.queuedCount, 2);
  resolvers.get(ids[1])!(`blob:orig-${ids[1]}`);
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(startedOrder[5], ids[0]); // Retried item ran BEFORE queued ids[5]!

  // Drain remaining downloads.
  resolvers.get(ids[2])!(`blob:orig-${ids[2]}`);
  resolvers.get(ids[3])!(`blob:orig-${ids[3]}`);
  resolvers.get(ids[4])!(`blob:orig-${ids[4]}`);
  resolvers.get(ids[0])!(`blob:orig-${ids[0]}`);
  await new Promise((r) => setTimeout(r, 10));
  resolvers.get(ids[5])!(`blob:orig-${ids[5]}`);
  await new Promise((r) => setTimeout(r, 10));

  assert.equal(queue.activeCount, 0);
  assert.equal(queue.queuedCount, 0);
  for (const id of ids) {
    const st = queue.getState(id);
    assert.equal(st.status, "ready");
  }

  // Cache hit notification runs outside mutation section even when already cached.
  const hitCountBefore = observedChanges.length;
  queue.enqueue([ids[0]], loader);
  assert.equal(observedChanges.length, hitCountBefore + 1);
  assert.equal(observedChanges[observedChanges.length - 1].status, "ready");
  assert.equal(observedChanges[observedChanges.length - 1].activeCountDuringNotify, 0);
});

test("EagerOriginalDownloadQueue epoch + trackerToken guard prevents stale download from clobbering new epoch", async () => {
  const cached = new Map<string, string>();
  const resolvers: Array<(url: string) => void> = [];
  const abortedSignals: boolean[] = [];

  const queue = new EagerOriginalDownloadQueue({
    getCachedUrl: (id) => cached.get(id) ?? null,
  });

  const makeLoader = (idx: number) => (_id: string, ctx: { signal: AbortSignal }) =>
    new Promise<string>((resolve) => {
      ctx.signal.addEventListener("abort", () => {
        abortedSignals[idx] = true;
      });
      resolvers[idx] = resolve;
    });

  // Start epoch 0 download for ATT_1.
  queue.enqueue([ATT_1], makeLoader(0));
  assert.equal(queue.currentEpoch, 0);
  assert.equal(queue.activeCount, 1);

  // Switch channel -> advances epoch to 1, aborts epoch 0 signal, resets state to idle.
  queue.clearForChannelSwitch();
  assert.equal(queue.currentEpoch, 1);
  assert.equal(abortedSignals[0], true);
  assert.equal(queue.activeCount, 0);
  assert.equal(queue.getState(ATT_1).status, "idle");

  // Start epoch 1 download for the SAME ATT_1.
  queue.enqueue([ATT_1], makeLoader(1));
  assert.equal(queue.activeCount, 1);

  // Stale epoch 0 promise resolves late -> MUST NOT delete or overwrite epoch 1 active entry!
  resolvers[0]("blob:stale-epoch-0");
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(queue.activeCount, 1);
  assert.equal(queue.getState(ATT_1).status, "downloading");

  // Epoch 1 resolves cleanly -> transitions to ready with epoch 1 URL.
  cached.set(ATT_1, "blob:fresh-epoch-1");
  resolvers[1]("blob:fresh-epoch-1");
  await new Promise((r) => setTimeout(r, 10));
  assert.equal(queue.activeCount, 0);
  assert.deepEqual(queue.getState(ATT_1), { status: "ready", objectUrl: "blob:fresh-epoch-1" });
});

test("LRU eviction transitions ready -> idle (never downloading), open gate & ARIA helpers match spec", async () => {
  const revoked: string[] = [];
  const events: Array<{ id: string; status: string }> = [];
  const cache = new BoundedAttachmentObjectUrlCache({
    maxBytes: 100,
    maxEntries: 1,
    revokeObjectUrl: (url) => revoked.push(url),
    onEvict: (entry) => {
      if (entry.variant === "original") {
        queue.handleCacheEviction(entry.attachmentId, entry.objectUrl);
      }
    },
  });
  const queue = new EagerOriginalDownloadQueue({
    getCachedUrl: (id) =>
      cache.get({ serverUrl: "https://s.example", identity: "alice", attachmentId: id, variant: "original" })
        ?.objectUrl ?? null,
  });
  queue.subscribe((c) => events.push({ id: c.attachmentId, status: c.state.status }));

  // Download ATT_1 into cache.
  queue.enqueue([ATT_1], async () => {
    cache.set(
      { serverUrl: "https://s.example", identity: "alice", attachmentId: ATT_1, variant: "original" },
      { objectUrl: "blob:orig-1", byteLength: 50, mimeType: "image/jpeg" },
    );
    return "blob:orig-1";
  });
  await new Promise((r) => setTimeout(r, 10));
  assert.deepEqual(queue.getState(ATT_1), { status: "ready", objectUrl: "blob:orig-1" });

  // Inserting ATT_2 evicts ATT_1 -> must revoke URL and emit idle (NO perpetual spinner).
  cache.set(
    { serverUrl: "https://s.example", identity: "alice", attachmentId: ATT_2, variant: "original" },
    { objectUrl: "blob:orig-2", byteLength: 50, mimeType: "image/jpeg" },
  );
  assert.deepEqual(revoked, ["blob:orig-1"]);
  assert.deepEqual(queue.getState(ATT_1), { status: "idle" });
  assert.ok(events.some((e) => e.id === ATT_1 && e.status === "idle"));

  // Open gate policy.
  assert.deepEqual(evaluateQuickLookOpenGate({ status: "idle" }), { kind: "blocked_not_ready" });
  assert.deepEqual(evaluateQuickLookOpenGate({ status: "downloading" }), { kind: "blocked_downloading" });
  assert.deepEqual(evaluateQuickLookOpenGate({ status: "ready", objectUrl: "blob:orig-2" }), {
    kind: "allowed",
    objectUrl: "blob:orig-2",
  });
  assert.deepEqual(evaluateQuickLookOpenGate({ status: "failed", errorMessage: "Request timed out" }), {
    kind: "retry_required",
    errorMessage: "Request timed out",
  });

  // Zero-secret error sanitizer.
  assert.equal(sanitizeOriginalDownloadError(new Error("fetch failed: timeout secret=abc")), "Request timed out");
  assert.equal(sanitizeOriginalDownloadError(new TypeError("Failed to fetch https://x?token=secret")), "Network connection lost");
  assert.equal(sanitizeOriginalDownloadError({ status: 503, message: "token=xyz" }), "Unable to reach server");
  assert.equal(sanitizeOriginalDownloadError(new Error("HTTP 401 Bearer eyJ.a.b")), "Download failed");

  // VoiceOver ARIA labels.
  assert.match(formatOriginalDownloadAriaLabel("Image attachment", { status: "downloading" }), /Downloading full-resolution image/);
  assert.match(
    formatOriginalDownloadAriaLabel("Image attachment", { status: "failed", errorMessage: "Request timed out" }),
    /Full-resolution download failed.*Activate to retry/,
  );
  assert.match(
    formatOriginalDownloadAriaLabel("Image attachment", { status: "ready", objectUrl: "blob:x" }),
    /Click or press Space to open in Quick Look/,
  );

  // Newest-first message collector preserves intra-message stack order.
  assert.deepEqual(
    collectNewestFirstAttachmentIds([
      { attachmentIds: [ATT_1, ATT_2] },
      { attachmentIds: [ATT_3, ATT_1] },
    ]),
    [ATT_3, ATT_1, ATT_2],
  );
});

test("MumboWebClientController eagerly downloads originals on history load & receipt, cancels on channel switch, and revokes Blob URLs", async () => {
  const joinToken = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.eager-secret";
  const requestedOriginals: string[] = [];
  const abortedOriginals: string[] = [];
  let urlSeq = 1;
  const revokedUrls: string[] = [];
  let releaseAtt3!: () => void;
  const att3Gate = new Promise<void>((resolve) => {
    releaseAtt3 = resolve;
  });

  const textHandlers = new Map<
    string,
    (reader: LiveKitTextStreamReaderLike, participant: { identity: string }) => void | Promise<void>
  >();
  const fakeRoom: LiveKitRoomLike = {
    localParticipant: { identity: "alice", setMicrophoneEnabled: async () => undefined },
    remoteParticipants: new Map(),
    connect: async () => undefined,
    disconnect: async () => undefined,
    registerTextStreamHandler: (topic, handler) => {
      textHandlers.set(topic, handler);
    },
    unregisterTextStreamHandler: (topic) => {
      textHandlers.delete(topic);
    },
    on: () => undefined,
    off: () => undefined,
  };
  const transport = new LiveKitWebVoiceTransport({ roomFactory: { createRoom: () => fakeRoom } });

  const mockFetch: typeof fetch = async (input, init) => {
    const url = String(input);
    if (url.endsWith("/healthz")) return new Response(JSON.stringify({ status: "ok" }), { status: 200 });
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Test",
          version: "1.0.0",
          protocol_version: "1",
          livekit_url: "ws://127.0.0.1:7880",
          root_channel_id: "root",
          channel_count: 2,
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            { id: "root", parent_id: null, name: "Lobby", description: "", position: 0, max_users: 0, room_name: "mumbo-root", created_at: "2026-12-25T00:00:00Z" },
            { id: "other", parent_id: null, name: "Studio", description: "", position: 1, max_users: 0, room_name: "mumbo-other", created_at: "2026-12-25T00:00:00Z" },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.endsWith("/api/v1/presence")) return new Response(JSON.stringify({ participants: [] }), { status: 200 });
    if (url.endsWith("/api/v1/channels/root/token")) {
      return new Response(
        JSON.stringify({
          url: "ws://127.0.0.1:7880",
          token: joinToken,
          channel_id: "root",
          room_name: "mumbo-root",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-25T01:00:00Z",
        }),
        { status: 200 },
      );
    }
    if (url.includes("/api/v1/channels/root/messages")) {
      return new Response(
        JSON.stringify({
          messages: [
            {
              id: "hist-new",
              seq: 2,
              client_msg_id: "22222222-2222-4222-8222-222222222222",
              scope: "channel",
              channel_id: "root",
              sender_identity: "bob",
              body: "",
              format: "plain",
              attachment_ids: [ATT_2],
              created_at: "2026-12-25T00:02:00Z",
            },
            {
              id: "hist-old",
              seq: 1,
              client_msg_id: "11111111-1111-4111-8111-111111111111",
              scope: "channel",
              channel_id: "root",
              sender_identity: "bob",
              body: "",
              format: "plain",
              attachment_ids: [ATT_1],
              created_at: "2026-12-25T00:01:00Z",
            },
          ],
        }),
        { status: 200 },
      );
    }
    if (url.includes("/api/v1/channels/other/messages")) {
      return new Response(JSON.stringify({ messages: [] }), { status: 200 });
    }
    if (url.includes("variant=original")) {
      const match = url.match(/att_[0-9a-f]{32}/);
      const id = match?.[0] ?? "unknown";
      requestedOriginals.push(id);
      if (id === ATT_3) {
        init?.signal?.addEventListener("abort", () => abortedOriginals.push(id));
        await att3Gate;
      }
      return new Response(new Uint8Array([9, 8, 7]), {
        status: 200,
        headers: { "Content-Type": "image/jpeg", ETag: `"${id}"` },
      });
    }
    return new Response("not found", { status: 404 });
  };

  const controller = new MumboWebClientController({
    transport,
    fetchImpl: mockFetch,
    createObjectUrl: () => `blob:eager-${urlSeq++}`,
    revokeObjectUrl: (url) => revokedUrls.push(url),
  });

  try {
    controller.setServerUrl("http://127.0.0.1:8080");
    controller.setDisplayName("Alice");
    controller.setIdentity("alice");
    assert.equal(await controller.connectToServer(), true);
    assert.equal(await controller.joinChannel("root"), true);

    await new Promise((r) => setTimeout(r, 25));
    // Newest-first eager order: ATT_2 before ATT_1!
    assert.equal(requestedOriginals[0], ATT_2);
    assert.equal(requestedOriginals[1], ATT_1);
    assert.equal(controller.getState().originalDownloadStatesById[ATT_1]?.status, "ready");
    assert.equal(controller.getState().originalDownloadStatesById[ATT_2]?.status, "ready");

    // Incoming text stream triggers eager .original download for ATT_3.
    const handler = textHandlers.get("mumbo.text.chat");
    assert.ok(handler);
    await handler(
      {
        readAll: async () =>
          JSON.stringify({
            id: "rx-att-3",
            body: "",
            attachment_ids: [ATT_3],
            sent_at: "2026-12-25T00:05:00Z",
          }),
      },
      { identity: "bob" },
    );
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(controller.getState().originalDownloadStatesById[ATT_3]?.status, "downloading");

    // Switching viewed channel cancels in-flight ATT_3 download & revokes cached Blob URLs.
    controller.selectChannel("other");
    assert.ok(abortedOriginals.includes(ATT_3));
    assert.equal(controller.getAttachmentCacheStats().entries, 0);
    assert.ok(revokedUrls.includes("blob:eager-1"));
    assert.ok(revokedUrls.includes("blob:eager-2"));
    assert.deepEqual(controller.getState().originalDownloadStatesById, {});

    // Late completion of cancelled ATT_3 download must NOT repopulate cache or state.
    releaseAtt3();
    await new Promise((r) => setTimeout(r, 15));
    assert.equal(controller.getAttachmentCacheStats().entries, 0);
    assert.deepEqual(controller.getState().originalDownloadStatesById, {});
  } finally {
    controller.dispose();
  }
});

// MARK: - HDR, Live Photo & Expired-Media UX (#593)

test("HDR & Live Photo helpers, MIME allowlist, audio policy, and localized expired copy", () => {
  assert.deepEqual(ALLOWED_LIVE_VIDEO_MIME_TYPES, ["video/mp4", "video/quicktime"]);
  assert.equal(MAX_LIVE_VIDEO_BYTES, 15 * 1024 * 1024);
  assert.equal(MAX_LIVE_VIDEO_DURATION_MS, 6000);

  assert.equal(isAllowedLiveVideoMimeType("video/mp4"), true);
  assert.equal(isAllowedLiveVideoMimeType("VIDEO/QUICKTIME; codecs=avc1"), true);
  assert.equal(isAllowedLiveVideoMimeType("image/svg+xml"), false);
  assert.equal(isAllowedLiveVideoMimeType("text/html"), false);
  assert.equal(isAllowedLiveVideoMimeType("image/jpeg"), false);
  assert.equal(isAllowedLiveVideoMimeType("application/octet-stream"), false);

  const legacy = makeAttachment(ATT_1);
  assert.equal(isHdrAttachment(legacy), false);
  assert.equal(isLivePhotoAttachment(legacy), false);

  const hdrLive: Attachment = {
    ...legacy,
    is_hdr: true,
    hdr_format: "gain_map_jpeg",
    media_kind: "live_photo",
    live_video_mime_type: "video/quicktime",
    live_video_size_bytes: 2_500_000,
    live_video_etag: '"lv-etag"',
    live_video_duration_ms: 2800,
    live_video_url: `/api/v1/attachments/${ATT_1}?variant=live_video`,
  };
  assert.equal(isHdrAttachment(hdrLive), true);
  assert.equal(isLivePhotoAttachment(hdrLive), true);

  // Encrypted attachments fail closed for HDR/Live Photo rendering.
  const encrypted: Attachment = {
    ...hdrLive,
    encrypted: true,
    live_video_mime_type: "application/octet-stream",
  };
  assert.equal(isHdrAttachment(encrypted), false);
  assert.equal(isLivePhotoAttachment(encrypted), false);

  // Audio policy: default muted on voice call, deafened, or hover; explicit override works.
  assert.deepEqual(
    resolveLivePhotoAudioPolicy({ isVoiceCallActive: true, isDeafened: false }),
    { defaultMuted: true, effectiveMuted: true },
  );
  assert.deepEqual(
    resolveLivePhotoAudioPolicy({ isVoiceCallActive: false, isDeafened: true }),
    { defaultMuted: true, effectiveMuted: true },
  );
  assert.deepEqual(
    resolveLivePhotoAudioPolicy({ isVoiceCallActive: false, isDeafened: false, isHoverTriggered: true }),
    { defaultMuted: true, effectiveMuted: true },
  );
  assert.deepEqual(
    resolveLivePhotoAudioPolicy({
      isVoiceCallActive: true,
      isDeafened: true,
      hasExplicitUserUnmute: true,
    }),
    { defaultMuted: true, effectiveMuted: false },
  );
  assert.deepEqual(
    resolveLivePhotoAudioPolicy({
      isVoiceCallActive: false,
      isDeafened: false,
      hasExplicitUserMute: true,
    }),
    { defaultMuted: false, effectiveMuted: true },
  );

  // Expired error detection & localized copy.
  assert.equal(isAttachmentExpiredError(new MumboAPIError(410, "attachment_expired", "gone")), true);
  assert.equal(isAttachmentExpiredError({ statusCode: 410 }), true);
  assert.equal(isAttachmentExpiredError({ code: "attachment_expired" }), true);
  assert.equal(isAttachmentExpiredError(new MumboAPIError(404, "not_found", "nope")), false);
  assert.equal(sanitizeOriginalDownloadError(new MumboAPIError(410, "attachment_expired", "gone")), "Media expired");

  assert.equal(formatRetentionDuration(604_800, "en"), "Retention: 7d");
  assert.equal(formatRetentionDuration(604_800, "zh-Hans"), "保留期：7 天");
  assert.equal(formatRetentionDuration(7200, "en"), "Retention: 2h");
  assert.equal(formatRetentionDuration(null, "en"), null);
  assert.equal(getExpiredMediaCopy("en").title, "Media expired");
  assert.equal(getExpiredMediaCopy("zh-CN").title, "图片已过期");
});

test("ServerInfo decodes optional retention_policy and remains backward-compatible", async () => {
  let payload: unknown = {
    name: "Mumbo",
    version: "1.0.0",
    protocol_version: "1",
    root_channel_id: "root",
    channel_count: 1,
    retention_policy: {
      message_retention_seconds: 2_592_000,
      attachment_retention_seconds: 604_800,
      max_retention_seconds: 7_776_000,
    },
  };
  const api = new MumboAPIClient("https://mumbo.test", async () => {
    return new Response(JSON.stringify(payload), {
      status: 200,
      headers: { "Content-Type": "application/json" },
    });
  });

  const withPolicy = await api.getServerInfo();
  assert.deepEqual(withPolicy.retention_policy, {
    message_retention_seconds: 2_592_000,
    attachment_retention_seconds: 604_800,
    max_retention_seconds: 7_776_000,
  });

  payload = {
    name: "Mumbo Legacy",
    version: "0.9.0",
    protocol_version: "1",
    root_channel_id: "root",
    channel_count: 1,
  };
  const legacy = await api.getServerInfo();
  assert.equal(legacy.retention_policy, undefined);
});

test("downloadAttachment supports variant=live_video with Range/206, MIME allowlist, and 410 redaction", async () => {
  const secretJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.secretSigXYZ";
  const seenRequests: Array<{ url: string; headers: Headers; cache?: RequestCache }> = [];
  let responder: () => Response = () =>
    new Response(new Uint8Array([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70]), {
      status: 206,
      headers: {
        "Content-Type": "video/mp4",
        "Content-Range": "bytes 0-7/1024",
        ETag: '"live-1"',
      },
    });

  const api = new MumboAPIClient("https://mumbo.test", async (input, init) => {
    seenRequests.push({
      url: String(input),
      headers: new Headers(init?.headers),
      cache: init?.cache,
    });
    return responder();
  });

  // Valid 206 Partial Content Range response.
  const partial = await api.downloadAttachment(ATT_1, {
    token: secretJwt,
    variant: "live_video",
    range: "bytes=0-7",
  });
  assert.equal(partial.status, "ok");
  assert.equal(partial.variant, "live_video");
  assert.equal(partial.isPartial, true);
  assert.equal(partial.contentRange, "bytes 0-7/1024");
  assert.equal(partial.mimeType, "video/mp4");
  assert.equal(seenRequests[0].url, `https://mumbo.test/api/v1/attachments/${ATT_1}?variant=live_video`);
  assert.equal(seenRequests[0].headers.get("Authorization"), `Bearer ${secretJwt}`);
  assert.equal(seenRequests[0].headers.get("Range"), "bytes=0-7");
  assert.equal(seenRequests[0].cache, "no-store");
  assert.equal(seenRequests[0].url.includes(secretJwt), false);

  // Reject unsafe MIME types strictly for live_video.
  for (const badMime of ["image/svg+xml", "text/html", "application/octet-stream"]) {
    responder = () =>
      new Response("<svg/>", {
        status: 200,
        headers: { "Content-Type": badMime },
      });
    await assert.rejects(
      () => api.downloadAttachment(ATT_1, { token: secretJwt, variant: "live_video" }),
      (err: unknown) => err instanceof MumboAPIError && err.status === 415 && err.code === "unsupported_media_type",
    );
  }

  // 410 Gone redacts leaked bearer JWT.
  responder = () =>
    new Response(
      JSON.stringify({
        error: {
          code: "attachment_expired",
          message: `Expired for Bearer ${secretJwt}`,
        },
      }),
      { status: 410, headers: { "Content-Type": "application/json" } },
    );
  await assert.rejects(
    () => api.downloadAttachment(ATT_1, { token: secretJwt, variant: "live_video" }),
    (err: unknown) => {
      assert.ok(err instanceof MumboAPIError);
      assert.equal(err.status, 410);
      assert.equal(err.code, "attachment_expired");
      assert.equal(isAttachmentExpiredError(err), true);
      assert.equal(err.message.includes(secretJwt), false);
      assert.ok(err.message.includes("[REDACTED]"));
      return true;
    },
  );
});

test("uploadAttachmentLiveVideo validates ID, MIME, 15 MiB cap, and sends bearer PUT", async () => {
  const secretJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJib2IifQ.liveUploadSig";
  let capturedMethod = "";
  let capturedUrl = "";
  let capturedAuth = "";
  let capturedType = "";

  const api = new MumboAPIClient("https://mumbo.test", async (input, init) => {
    capturedMethod = init?.method ?? "";
    capturedUrl = String(input);
    const headers = new Headers(init?.headers);
    capturedAuth = headers.get("Authorization") ?? "";
    capturedType = headers.get("Content-Type") ?? "";
    return new Response(
      JSON.stringify({
        ...makeAttachment(ATT_1),
        media_kind: "live_photo",
        live_video_mime_type: "video/quicktime",
        live_video_size_bytes: 16,
      }),
      { status: 200, headers: { "Content-Type": "application/json" } },
    );
  });

  const movBlob = new Blob([new Uint8Array(16)], { type: "video/quicktime" });
  const updated = await api.uploadAttachmentLiveVideo({
    attachmentId: ATT_1,
    file: movBlob,
    token: secretJwt,
  });
  assert.equal(capturedMethod, "PUT");
  assert.equal(capturedUrl, `https://mumbo.test/api/v1/attachments/${ATT_1}/live-video`);
  assert.equal(capturedAuth, `Bearer ${secretJwt}`);
  assert.equal(capturedType, "video/quicktime");
  assert.equal(updated.media_kind, "live_photo");

  // Reject disallowed MIME type.
  await assert.rejects(
    () =>
      api.uploadAttachmentLiveVideo({
        attachmentId: ATT_1,
        file: new Blob(["<svg/>"], { type: "image/svg+xml" }),
        token: secretJwt,
      }),
    (err: unknown) => err instanceof MumboAPIError && err.status === 415,
  );

  // Reject oversized live video (> 15 MiB).
  const oversized = { size: MAX_LIVE_VIDEO_BYTES + 1, type: "video/mp4" } as Blob;
  await assert.rejects(
    () =>
      api.uploadAttachmentLiveVideo({
        attachmentId: ATT_1,
        file: oversized,
        token: secretJwt,
      }),
    (err: unknown) => err instanceof MumboAPIError && err.status === 413,
  );
});

test("BoundedAttachmentObjectUrlCache scopes live_video and revokes across all variants", () => {
  const revoked: string[] = [];
  const cache = new BoundedAttachmentObjectUrlCache({
    maxBytes: 1024,
    maxEntries: 8,
    revokeObjectUrl: (url) => revoked.push(url),
  });

  cache.set(
    { serverUrl: "https://a.test", identity: "alice", attachmentId: ATT_1, variant: "thumb" },
    { objectUrl: "blob:thumb", byteLength: 10, mimeType: "image/jpeg" },
  );
  cache.set(
    { serverUrl: "https://a.test", identity: "alice", attachmentId: ATT_1, variant: "original" },
    { objectUrl: "blob:orig", byteLength: 20, mimeType: "image/jpeg" },
  );
  cache.set(
    { serverUrl: "https://a.test", identity: "alice", attachmentId: ATT_1, variant: "live_video" },
    { objectUrl: "blob:live-1", byteLength: 30, mimeType: "video/mp4" },
  );
  assert.equal(cache.getStats().entries, 3);

  // Overwriting live_video revokes old URL only.
  cache.set(
    { serverUrl: "https://a.test", identity: "alice", attachmentId: ATT_1, variant: "live_video" },
    { objectUrl: "blob:live-2", byteLength: 30, mimeType: "video/mp4" },
  );
  assert.deepEqual(revoked, ["blob:live-1"]);

  // deleteAllVariants clears thumb + original + live_video.
  const removed = cache.deleteAllVariants("https://a.test", "alice", ATT_1);
  assert.equal(removed, 3);
  assert.equal(cache.getStats().entries, 0);
  assert.deepEqual(revoked, ["blob:live-1", "blob:orig", "blob:thumb", "blob:live-2"]);
});

test("EagerOriginalDownloadQueue treats 410 Gone as terminal expired state with no retry", async () => {
  assert.deepEqual(evaluateQuickLookOpenGate({ status: "expired" }), { kind: "blocked_expired" });
  assert.equal(
    formatOriginalDownloadAriaLabel("Live Photo", { status: "expired" }, "en"),
    "Live Photo. Media expired",
  );
  assert.equal(
    formatOriginalDownloadAriaLabel("Live Photo", { status: "expired" }, "zh-Hans"),
    "Live Photo. 图片已过期",
  );

  const queue = new EagerOriginalDownloadQueue({ maxConcurrent: 2 });
  let attempts = 0;
  queue.enqueue([ATT_1], async () => {
    attempts += 1;
    throw new MumboAPIError(410, "attachment_expired", "Attachment expired");
  });

  await new Promise((r) => setTimeout(r, 15));
  assert.equal(attempts, 1);
  assert.deepEqual(queue.getState(ATT_1), { status: "expired" });

  // Passive re-enqueue and manual retry must both be ignored for expired items.
  queue.enqueue([ATT_1], async () => {
    attempts += 1;
    return "blob:should-not-happen";
  });
  queue.retry(ATT_1, async () => {
    attempts += 1;
    return "blob:should-not-happen";
  });
  await new Promise((r) => setTimeout(r, 15));
  assert.equal(attempts, 1);
  assert.deepEqual(queue.getState(ATT_1), { status: "expired" });
});

test("Controller loads live_video, fails closed on E2EE, transitions 410 to expired without toast, and revokes on disconnect", async () => {
  const revokedUrls: string[] = [];
  let urlSeq = 1;
  let expiredMode = false;

  const mockRoom: LiveKitRoomLike = {
    localParticipant: {
      identity: "alice",
      setMicrophoneEnabled: async () => undefined,
    },
    remoteParticipants: new Map(),
    connect: async () => undefined,
    disconnect: async () => undefined,
    on: () => undefined,
    off: () => undefined,
    registerTextStreamHandler: () => undefined,
    unregisterTextStreamHandler: () => undefined,
    registerByteStreamHandler: () => undefined,
    unregisterByteStreamHandler: () => undefined,
  };
  const factory: LiveKitRoomFactory = { createRoom: () => mockRoom };
  const transport = new LiveKitWebVoiceTransport({ roomFactory: factory });

  const mockFetch: typeof fetch = async (input, init) => {
    const url = String(input);
    const reqHeaders = new Headers(init?.headers);
    if (url.endsWith("/healthz")) {
      return new Response(JSON.stringify({ status: "ok" }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }
    if (url.endsWith("/api/v1/server")) {
      return new Response(
        JSON.stringify({
          name: "Mumbo Test",
          version: "1.0.0",
          protocol_version: "1",
          root_channel_id: "root",
          channel_count: 1,
          retention_policy: {
            message_retention_seconds: 2_592_000,
            attachment_retention_seconds: 604_800,
            max_retention_seconds: 7_776_000,
          },
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.endsWith("/api/v1/channels")) {
      return new Response(
        JSON.stringify({
          channels: [
            {
              id: "root",
              parent_id: null,
              name: "Lobby",
              description: "",
              position: 0,
              max_users: 16,
              room_name: "room-root",
              created_at: "2026-12-25T00:00:00Z",
            },
            {
              id: "secret",
              parent_id: null,
              name: "Secret",
              description: "",
              position: 1,
              max_users: 16,
              room_name: "room-secret",
              e2ee_enabled: true,
              created_at: "2026-12-25T00:00:00Z",
            },
          ],
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.endsWith("/api/v1/presence")) {
      return new Response(JSON.stringify({ participants: [] }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    }
    if (url.endsWith("/api/v1/channels/root/token")) {
      return new Response(
        JSON.stringify({
          url: "wss://livekit.test",
          token: "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhbGljZSJ9.sig",
          channel_id: "root",
          room_name: "room-root",
          identity: "alice",
          display_name: "Alice",
          expires_at: "2026-12-25T01:00:00Z",
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.includes("/api/v1/attachments/") && url.includes("variant=live_video")) {
      if (expiredMode) {
        return new Response(
          JSON.stringify({ error: { code: "attachment_expired", message: "Expired" } }),
          { status: 410, headers: { "Content-Type": "application/json" } },
        );
      }
      if (reqHeaders.get("Range")) {
        return new Response(new Uint8Array([0, 0, 0, 24]), {
          status: 206,
          headers: {
            "Content-Type": "video/mp4",
            "Content-Range": "bytes 0-3/8",
          },
        });
      }
      return new Response(new Uint8Array([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70]), {
        status: 200,
        headers: { "Content-Type": "video/mp4", ETag: '"lv-1"' },
      });
    }
    return new Response("not found", { status: 404 });
  };

  const controller = new MumboWebClientController({
    transport,
    fetchImpl: mockFetch,
    createObjectUrl: () => `blob:live-${urlSeq++}`,
    revokeObjectUrl: (url) => revokedUrls.push(url),
  });

  try {
    controller.setServerUrl("http://127.0.0.1:8080");
    controller.setDisplayName("Alice");
    controller.setIdentity("alice");
    assert.equal(await controller.connectToServer(), true);
    assert.equal(
      controller.getState().serverInfo?.retention_policy?.attachment_retention_seconds,
      604_800,
    );
    assert.equal(await controller.joinChannel("root"), true);

    // Load & release live_video URL cleanly (single consumer).
    const liveUrl = await controller.loadLiveVideoUrl(ATT_1);
    assert.equal(liveUrl, "blob:live-1");
    controller.releaseLiveVideoUrl(ATT_1);
    assert.ok(revokedUrls.includes("blob:live-1"));

    // Ref-counted leases: unhover/unmount release MUST NOT revoke while another consumer (e.g. modal) is active.
    const hoverUrl = await controller.loadLiveVideoUrl(ATT_1);
    const modalUrl = await controller.loadLiveVideoUrl(ATT_1);
    assert.equal(hoverUrl, "blob:live-2");
    assert.equal(modalUrl, "blob:live-2");
    controller.releaseLiveVideoUrl(ATT_1);
    assert.equal(revokedUrls.includes("blob:live-2"), false);
    assert.equal(controller.getCachedAttachmentUrl(ATT_1, "live_video"), "blob:live-2");
    controller.releaseLiveVideoUrl(ATT_1);
    assert.ok(revokedUrls.includes("blob:live-2"));

    // Load HTTP Range slice (206 Partial Content).
    const slice = await controller.loadLiveVideoRange(ATT_1, "bytes=0-3");
    assert.ok(slice);
    assert.equal(slice.isPartial, true);
    assert.equal(slice.contentRange, "bytes 0-3/8");
    assert.equal(slice.data.byteLength, 4);

    // Fail closed when selected channel has E2EE enabled.
    controller.selectChannel("secret");
    assert.equal(await controller.loadLiveVideoUrl(ATT_3), null);
    assert.equal(await controller.loadLiveVideoRange(ATT_3, "bytes=0-3"), null);
    controller.selectChannel("root");

    // 410 Gone transitions state to terminal expired with zero error toasts.
    const toastCountBefore = controller.getState().toasts.length;
    expiredMode = true;
    const expiredResult = await controller.loadLiveVideoUrl(ATT_2);
    assert.equal(expiredResult, null);
    assert.deepEqual(controller.getState().originalDownloadStatesById[ATT_2], {
      status: "expired",
    });
    assert.equal(
      controller.getState().toasts.slice(toastCountBefore).some((t) => t.tone === "error"),
      false,
    );

    // Disconnect revokes cached URLs.
    expiredMode = false;
    const liveUrl3 = await controller.loadLiveVideoUrl(ATT_1);
    assert.equal(liveUrl3, "blob:live-3");
    await controller.disconnectServer();
    assert.ok(revokedUrls.includes("blob:live-3"));
  } finally {
    controller.dispose();
  }
});
