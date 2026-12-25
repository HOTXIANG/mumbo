import assert from "node:assert/strict";
import { test } from "node:test";

import {
  ATTACHMENT_UPLOAD_LIMITS,
  BoundedAttachmentObjectUrlCache,
  LiveKitWebVoiceTransport,
  MumboAPIClient,
  MumboAPIError,
  buildAttachmentCacheKey,
  buildJpegQualitySchedule,
  clampGalleryZoom,
  compressImageBlob,
  computeScaledDimensions,
  detectAnimatedGif,
  formatAttachmentBytes,
  formatAttachmentDimensions,
  isAllowedAttachmentMimeType,
  isValidAttachmentId,
  redactSecretsFromError,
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
