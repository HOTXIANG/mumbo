import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { resolve } from "node:path";
import { test } from "node:test";

import {
  MumboEventStreamClient,
  PUBLIC_EVENT_TYPES,
  shouldAdvancePublicEventID,
} from "../src/events.ts";
import type { PublicEvent } from "../src/events.ts";
import {
  LiveKitWebVoiceTransport,
  MumboAPIClient,
  MumboAPIError,
} from "../src/index.ts";
import type {
  LiveKitEventHandler,
  LiveKitRoomFactory,
  LiveKitRoomLike,
} from "../src/index.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import {
  applyPublicEvent,
  areChatGroupRowPropsEqual,
  dedupeAndMergeMessages,
  dtoToChatMessageEntry,
  getMessageEditLabels,
  groupChatMessages,
  isMessageEditableByUser,
  isUnchangedMessageEdit,
  resolveComposerQuickEditKeyAction,
  resolveLatestEditableMessage,
} from "../src/app/state.ts";
import type {
  ChatGroupRowComparable,
  ChatMessageEntry,
  StorageLike,
} from "../src/app/state.ts";

class MemoryStorage implements StorageLike {
  readonly data = new Map<string, string>();
  getItem(key: string): string | null {
    return this.data.get(key) ?? null;
  }
  setItem(key: string, value: string): void {
    this.data.set(key, value);
  }
  removeItem(key: string): void {
    this.data.delete(key);
  }
}

class FakeRoom implements LiveKitRoomLike {
  isRecording = false;
  disconnectCount = 0;
  localParticipant = {
    identity: "alice",
    setMicrophoneEnabled: async () => undefined,
  };
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();
  async connect(): Promise<void> {}
  async disconnect(): Promise<void> {
    this.disconnectCount += 1;
  }
  on(event: string, handler: LiveKitEventHandler): void {
    const bucket = this.handlers.get(event) ?? new Set<LiveKitEventHandler>();
    bucket.add(handler);
    this.handlers.set(event, bucket);
  }
  off(event: string, handler: LiveKitEventHandler): void {
    this.handlers.get(event)?.delete(handler);
  }
}

function makeRoomFactory(): LiveKitRoomFactory {
  return {
    createRoom: () => new FakeRoom(),
  };
}

function makeJsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function makeSseResponse(chunks: string[]): Response {
  const encoder = new TextEncoder();
  let idx = 0;
  const stream = new ReadableStream<Uint8Array>({
    pull(controller) {
      if (idx < chunks.length) {
        controller.enqueue(encoder.encode(chunks[idx++]));
      } else {
        controller.close();
      }
    },
  });
  return new Response(stream, {
    status: 200,
    headers: { "Content-Type": "text/event-stream" },
  });
}

function makeEntry(overrides: Partial<ChatMessageEntry> = {}): ChatMessageEntry {
  return {
    id: "msg-1",
    channelId: "general",
    kind: "chat",
    senderId: "alice",
    senderName: "Alice",
    body: "Hello world",
    sentAtIso: "2026-12-24T12:00:00Z",
    status: "sent",
    seq: 1,
    ...overrides,
  };
}

test("updateChannelMessage sends PATCH, encodes paths, preserves explicit empty mentions, and omits undefined mentions", async () => {
  const calls: Array<{ url: string; init: RequestInit | undefined; body: Record<string, unknown> }> = [];
  const api = new MumboAPIClient("https://mumbo.example.test", async (url, init) => {
    calls.push({
      url: String(url),
      init,
      body: JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>,
    });
    return makeJsonResponse({
      deduplicated: false,
      message: {
        id: "msg/1",
        seq: 10,
        client_msg_id: "cid-1",
        scope: "channel",
        channel_id: "room alpha",
        sender_identity: "alice",
        body: "Updated body",
        format: "plain",
        created_at: "2026-12-24T12:00:00Z",
        edited_at: "2026-12-24T12:05:00Z",
      },
    });
  });

  const res1 = await api.updateChannelMessage(
    "room alpha",
    "msg/1",
    {
      body: "Updated body",
      mention_identities: [],
      mention_all: false,
    },
    "tok-secret-123",
  );
  assert.equal(res1.message.edited_at, "2026-12-24T12:05:00Z");
  assert.equal(calls[0].url, "https://mumbo.example.test/api/v1/channels/room%20alpha/messages/msg%2F1");
  assert.equal(calls[0].init?.method, "PATCH");
  const h1 = calls[0].init?.headers as Record<string, string>;
  assert.equal(h1.Authorization, "Bearer tok-secret-123");
  assert.deepEqual(calls[0].body.mention_identities, []);
  assert.equal(calls[0].body.mention_all, false);

  await api.updateChannelMessage("general", "msg-2", { body: "Keep mentions" }, "tok-secret-123");
  assert.equal("mention_identities" in calls[1].body, false);
  assert.equal("mention_all" in calls[1].body, false);
});

test("updateDirectMessage enforces cache no-store, rejects mention_all, validates inputs, and redacts tokens", async () => {
  const secretToken = "jwt-super-secret-value";
  let seenUrl = "";
  let seenInit: RequestInit | undefined;
  let seenBody: Record<string, unknown> = {};
  let nextStatus = 200;
  let nextResp: unknown = {
    deduplicated: false,
    message: {
      id: "dm-1",
      seq: 3,
      client_msg_id: "cid-dm-1",
      scope: "direct",
      sender_identity: "alice",
      recipient_identity: "bob",
      body: "DM updated",
      format: "plain",
      created_at: "2026-12-24T12:00:00Z",
      edited_at: "2026-12-24T12:02:00Z",
    },
  };

  const api = new MumboAPIClient("https://mumbo.example.test", async (url, init) => {
    seenUrl = String(url);
    seenInit = init;
    seenBody = JSON.parse(String(init?.body ?? "{}")) as Record<string, unknown>;
    return makeJsonResponse(nextResp, nextStatus);
  });

  await assert.rejects(
    () => api.updateDirectMessage("", "dm-1", { body: "x" }, secretToken),
    (err: unknown) => err instanceof MumboAPIError && err.status === 400,
  );
  await assert.rejects(
    () => api.updateDirectMessage("bob", "", { body: "x" }, secretToken),
    (err: unknown) => err instanceof MumboAPIError && err.status === 400,
  );
  await assert.rejects(
    () => api.updateDirectMessage("bob", "dm-1", { body: "x" }, "  "),
    (err: unknown) => err instanceof MumboAPIError && err.status === 401,
  );
  await assert.rejects(
    () =>
      api.updateDirectMessage("bob", "dm-1", { body: "@all hi", mention_all: true }, secretToken),
    (err: unknown) =>
      err instanceof MumboAPIError && err.status === 400 && err.code === "invalid_message",
  );

  await api.updateDirectMessage("bob smith", "dm/1", { body: "DM updated", mention_identities: [] }, secretToken);
  assert.equal(seenUrl, "https://mumbo.example.test/api/v1/direct-messages/bob%20smith/messages/dm%2F1");
  assert.equal(seenInit?.method, "PATCH");
  assert.equal(seenInit?.cache, "no-store");
  assert.equal("mention_all" in seenBody, false);
  assert.deepEqual(seenBody.mention_identities, []);

  for (const [status, code] of [
    [400, "invalid_message"],
    [403, "forbidden"],
    [409, "message_deleted"],
    [413, "payload_too_large"],
    [429, "rate_limited"],
  ] as const) {
    nextStatus = status;
    nextResp = { error: { code, message: `failed with ${secretToken}` } };
    await assert.rejects(
      () => api.updateDirectMessage("bob", "dm-1", { body: "retry" }, secretToken),
      (err: unknown) => {
        assert.ok(err instanceof MumboAPIError);
        assert.equal(err.status, status);
        assert.equal(err.code, code);
        assert.equal(err.message.includes(secretToken), false);
        return true;
      },
    );
  }
});

test("events.ts parses canonical message_updated fixture and ephemeral direct_message_updated safely", async () => {
  assert.ok(PUBLIC_EVENT_TYPES.includes("message_updated"));
  assert.ok(PUBLIC_EVENT_TYPES.includes("direct_message_updated"));

  assert.equal(
    shouldAdvancePublicEventID({ id: 99, type: "direct_message_updated" }, "99"),
    false,
  );
  assert.equal(
    shouldAdvancePublicEventID({ id: 0, type: "direct_message_updated" }, undefined),
    false,
  );
  assert.equal(
    shouldAdvancePublicEventID({ id: 15, type: "message_updated" }, "15"),
    true,
  );

  const fixturePath = resolve(import.meta.dirname, "../../../protocol/fixtures/sse_message_updated.json");
  const fixtureRaw = readFileSync(fixturePath, "utf8");
  const dmUpdatedPayload = JSON.stringify({
    id: 77,
    timestamp: "2026-12-24T12:09:00Z",
    type: "direct_message_updated",
    channel_id: "should-strip",
    message: {
      id: "dm-100",
      seq: 5,
      client_msg_id: "cid-dm-100",
      scope: "direct",
      sender_identity: "alice",
      recipient_identity: "bob",
      body: "Edited DM",
      format: "plain",
      mention_all: true,
      created_at: "2026-12-24T12:07:00Z",
      edited_at: "2026-12-24T12:09:00Z",
    },
  });

  const sseBody =
    `id: 15\nevent: message_updated\ndata: ${fixtureRaw.replace(/\s+/g, " ")}\n\n` +
    `id: 77\nevent: direct_message_updated\ndata: ${dmUpdatedPayload}\n\n`;

  const createdEvents: PublicEvent[] = [];
  const updatedEvents: PublicEvent[] = [];
  const dmCreatedEvents: PublicEvent[] = [];
  const dmUpdatedEvents: PublicEvent[] = [];

  const stream = new MumboEventStreamClient({
    baseUrl: "https://mumbo.example.test",
    bearerToken: "tok",
    fetchImpl: async () => makeSseResponse([sseBody]),
    reconnectPolicy: { maxAttempts: 0 },
  });
  stream.subscribeMessageEvents((e) => createdEvents.push(e));
  stream.subscribeMessageUpdatedEvents((e) => updatedEvents.push(e));
  stream.subscribeDirectMessageEvents((e) => dmCreatedEvents.push(e));
  stream.subscribeDirectMessageUpdatedEvents((e) => dmUpdatedEvents.push(e));
  stream.start();

  await new Promise((r) => setTimeout(r, 40));
  stream.stop();

  assert.equal(createdEvents.length, 0);
  assert.equal(dmCreatedEvents.length, 0);
  assert.equal(updatedEvents.length, 1);
  assert.equal(updatedEvents[0].type, "message_updated");
  assert.equal(updatedEvents[0].channel_id, "general");
  assert.equal(updatedEvents[0].message?.edited_at, "2026-12-24T12:08:00Z");
  assert.equal(updatedEvents[0].message?.body, "Hello from Mumbo (edited)!");

  assert.equal(dmUpdatedEvents.length, 1);
  assert.equal(dmUpdatedEvents[0].type, "direct_message_updated");
  assert.equal(dmUpdatedEvents[0].id, 0);
  assert.equal(dmUpdatedEvents[0].channel_id, undefined);
  assert.equal(dmUpdatedEvents[0].message?.mention_all, undefined);
  assert.equal(dmUpdatedEvents[0].message?.edited_at, "2026-12-24T12:09:00Z");
  // Public replay cursor must remain at 15, never advancing to DM frame id 77.
  assert.equal(stream.getLastEventId(), "15");
});

test("dedupeAndMergeMessages overwrites stale bodies on newer editedAt/deletedAt at equal id & seq and clears removed mentions", () => {
  const original = dtoToChatMessageEntry(
    {
      id: "m-1",
      seq: 42,
      client_msg_id: "c-1",
      scope: "channel",
      channel_id: "general",
      sender_identity: "alice",
      body: "Original @bob @all",
      format: "plain",
      mention_identities: ["bob"],
      mention_all: true,
      created_at: "2026-12-24T12:00:00Z",
    },
    "general",
  );
  const edited = dtoToChatMessageEntry(
    {
      id: "m-1",
      seq: 42,
      client_msg_id: "c-1",
      scope: "channel",
      channel_id: "general",
      sender_identity: "alice",
      body: "Edited without mentions",
      format: "plain",
      created_at: "2026-12-24T12:00:00Z",
      edited_at: "2026-12-24T12:01:00Z",
    },
    "general",
  );

  const merged = dedupeAndMergeMessages([original], [edited]);
  assert.equal(merged.length, 1);
  assert.equal(merged[0].body, "Edited without mentions");
  assert.equal(merged[0].editedAt, "2026-12-24T12:01:00Z");
  assert.equal(merged[0].mentionIdentities, undefined);
  assert.equal(merged[0].mentionAll, undefined);

  // Stale history snapshot without editedAt must not revert the newer edit.
  const afterStale = dedupeAndMergeMessages(merged, [original]);
  assert.equal(afterStale[0].body, "Edited without mentions");
  assert.equal(afterStale[0].editedAt, "2026-12-24T12:01:00Z");

  // Newer deletedAt at same id & seq overwrites cleanly.
  const deleted = dtoToChatMessageEntry(
    {
      id: "m-1",
      seq: 42,
      client_msg_id: "c-1",
      scope: "channel",
      channel_id: "general",
      sender_identity: "alice",
      body: "",
      format: "plain",
      created_at: "2026-12-24T12:00:00Z",
      deleted_at: "2026-12-24T12:05:00Z",
    },
    "general",
  );
  const afterDelete = dedupeAndMergeMessages(merged, [deleted]);
  assert.equal(afterDelete[0].deletedAt, "2026-12-24T12:05:00Z");
  assert.equal(afterDelete[0].body, "");
});

test("applyPublicEvent handles message_updated and direct_message_updated with strict scope guards", () => {
  const chResult = applyPublicEvent([], [], {
    id: 2,
    timestamp: "2026-12-24T12:01:00Z",
    type: "message_updated",
    channel_id: "general",
    message: {
      id: "m-1",
      seq: 1,
      client_msg_id: "c-1",
      scope: "channel",
      channel_id: "general",
      sender_identity: "alice",
      body: "Updated",
      format: "plain",
      created_at: "2026-12-24T12:00:00Z",
      edited_at: "2026-12-24T12:01:00Z",
    },
  });
  assert.equal(chResult.messageUpdated?.channelId, "general");
  assert.equal(chResult.messageUpdated?.entry.editedAt, "2026-12-24T12:01:00Z");

  // Direct leak inside message_updated is dropped.
  const leakResult = applyPublicEvent([], [], {
    id: 3,
    timestamp: "2026-12-24T12:01:00Z",
    type: "message_updated",
    channel_id: "general",
    message: {
      id: "dm-leak",
      seq: 1,
      client_msg_id: "c-dm",
      scope: "direct",
      sender_identity: "alice",
      recipient_identity: "bob",
      body: "secret",
      format: "plain",
      created_at: "2026-12-24T12:00:00Z",
    },
  });
  assert.equal(leakResult.messageUpdated, undefined);

  // Authorized DM update resolves peer symmetrically and strips mention_all.
  const dmResult = applyPublicEvent(
    [],
    [],
    {
      id: 0,
      timestamp: "2026-12-24T12:02:00Z",
      type: "direct_message_updated",
      message: {
        id: "dm-1",
        seq: 1,
        client_msg_id: "c-dm-1",
        scope: "direct",
        sender_identity: "bob",
        recipient_identity: "alice",
        body: "edited dm",
        format: "plain",
        mention_all: true,
        created_at: "2026-12-24T12:00:00Z",
        edited_at: "2026-12-24T12:02:00Z",
      },
    },
    undefined,
    "alice",
  );
  assert.equal(dmResult.directMessageUpdated?.peerIdentity, "bob");
  assert.equal(dmResult.directMessageUpdated?.entry.mentionAll, undefined);
  assert.equal(dmResult.directMessageUpdated?.entry.editedAt, "2026-12-24T12:02:00Z");

  // Unauthorized third-party DM update is dropped.
  const thirdPartyResult = applyPublicEvent(
    [],
    [],
    {
      id: 0,
      timestamp: "2026-12-24T12:02:00Z",
      type: "direct_message_updated",
      message: {
        id: "dm-2",
        seq: 1,
        client_msg_id: "c-dm-2",
        scope: "direct",
        sender_identity: "charlie",
        recipient_identity: "bob",
        body: "not yours",
        format: "plain",
        created_at: "2026-12-24T12:00:00Z",
      },
    },
    undefined,
    "alice",
  );
  assert.equal(thirdPartyResult.directMessageUpdated, undefined);
});

test("areChatGroupRowPropsEqual detects editedAt and deletedAt changes", () => {
  const baseEntry = makeEntry({ id: "m-1", body: "Hello" });
  const editedEntry = makeEntry({ id: "m-1", body: "Hello", editedAt: "2026-12-24T12:05:00Z" });
  const deletedEntry = makeEntry({ id: "m-1", body: "", deletedAt: "2026-12-24T12:06:00Z" });

  const shared = {
    isDirectMode: false,
    selfIdentity: "alice",
    locale: "en",
    cacheEpoch: 0,
    retentionSeconds: null,
    isVoiceCallActive: false,
    isDeafened: false,
    ignoredIdentities: [] as string[],
    displayNameByIdentity: {},
    presenceAvatarUrlByIdentity: {},
    attachmentsById: {},
    originalDownloadStatesById: {},
    watermarksByMessageId: {},
    channelReadCursors: [],
    directPeerReceiptsByPeer: {},
    socialAliasesByIdentity: {},
    participants: [],
    historySenderNames: {},
  };

  const propsA: ChatGroupRowComparable = { ...shared, group: groupChatMessages([baseEntry], "alice")[0] };
  const propsAClone: ChatGroupRowComparable = { ...shared, group: groupChatMessages([makeEntry({ id: "m-1", body: "Hello" })], "alice")[0] };
  const propsEdited: ChatGroupRowComparable = { ...shared, group: groupChatMessages([editedEntry], "alice")[0] };
  const propsDeleted: ChatGroupRowComparable = { ...shared, group: groupChatMessages([deletedEntry], "alice")[0] };

  assert.equal(areChatGroupRowPropsEqual(propsA, propsAClone), true);
  assert.equal(areChatGroupRowPropsEqual(propsA, propsEdited), false);
  assert.equal(areChatGroupRowPropsEqual(propsEdited, propsDeleted), false);
});

test("resolveLatestEditableMessage filters eligibility properly in channels and DMs", () => {
  const entries: ChatMessageEntry[] = [
    makeEntry({ id: "old-own", senderId: "alice", body: "My first message", status: "sent" }),
    makeEntry({ id: "dm-own", variant: "pm", senderId: "alice", body: "Latest editable DM", status: "sent" }),
    makeEntry({ id: "peer-msg", senderId: "bob", body: "Bob message", status: "sent" }),
    makeEntry({ id: "sys-msg", kind: "system", senderId: "alice", body: "Joined", status: "sent" }),
    makeEntry({ id: "pending-own", senderId: "alice", body: "Sending...", status: "pending" }),
    makeEntry({ id: "failed-own", senderId: "alice", body: "Failed", status: "failed" }),
    makeEntry({ id: "deleted-own", senderId: "alice", body: "Gone", deletedAt: "2026-12-24T12:02:00Z", status: "sent" }),
    makeEntry({ id: "blank-own", senderId: "alice", body: "   \n  ", status: "sent" }),
  ];

  assert.equal(isMessageEditableByUser(entries[0], "alice"), true);
  assert.equal(isMessageEditableByUser(entries[0], "bob"), false);
  assert.equal(isMessageEditableByUser(entries[0], ""), false);
  assert.equal(resolveLatestEditableMessage(entries, "alice")?.id, "dm-own");
  assert.equal(resolveLatestEditableMessage(entries, "bob")?.id, "peer-msg");
  assert.equal(resolveLatestEditableMessage(entries, "charlie"), null);
  assert.equal(isUnchangedMessageEdit("  Hello  ", "Hello"), true);
  assert.equal(isUnchangedMessageEdit("Hello", "Hello!"), false);
});

test("resolveComposerQuickEditKeyAction enforces IME > @mention > ArrowUp quick edit > caret priority", () => {
  const base = {
    key: "ArrowUp",
    keyCode: 38,
    isComposing: false,
    shiftKey: false,
    altKey: false,
    metaKey: false,
    ctrlKey: false,
    isMentionPopoverOpen: false,
    draftLength: 0,
    pendingAttachmentCount: 0,
    isEditing: false,
    isReplying: false,
    canCompose: true,
    hasEditableMessage: true,
  };

  // IME wins over everything
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, isComposing: true }), "ignore");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, keyCode: 229 }), "ignore");
  assert.equal(
    resolveComposerQuickEditKeyAction({ ...base, isComposing: true, isMentionPopoverOpen: true }),
    "ignore",
  );
  assert.equal(
    resolveComposerQuickEditKeyAction({ ...base, key: "Escape", isEditing: true, isComposing: true }),
    "ignore",
  );

  // @mention popover wins over quick edit and Escape cancel edit
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, isMentionPopoverOpen: true }), "mention_up");
  assert.equal(
    resolveComposerQuickEditKeyAction({ ...base, key: "ArrowDown", isMentionPopoverOpen: true }),
    "mention_down",
  );
  assert.equal(
    resolveComposerQuickEditKeyAction({ ...base, key: "Escape", isMentionPopoverOpen: true, isEditing: true }),
    "mention_dismiss",
  );

  // ArrowUp quick edit guards
  assert.equal(resolveComposerQuickEditKeyAction(base), "edit_last_message");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, key: "ArrowDown" }), "pass_through");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, draftLength: 1 }), "pass_through");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, pendingAttachmentCount: 1 }), "pass_through");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, isEditing: true }), "pass_through");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, isReplying: true }), "pass_through");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, canCompose: false }), "pass_through");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, hasEditableMessage: false }), "pass_through");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, shiftKey: true }), "pass_through");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, metaKey: true }), "pass_through");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, ctrlKey: true }), "pass_through");

  // Escape cancels edit when mention popover is closed
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, key: "Escape", isEditing: true }), "cancel_edit");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, key: "Escape", isEditing: false }), "pass_through");

  // Enter submits without modifiers
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, key: "Enter" }), "submit");
  assert.equal(resolveComposerQuickEditKeyAction({ ...base, key: "Enter", shiftKey: true }), "pass_through");

  // EN/ZH localization labels
  assert.equal(getMessageEditLabels("en").editedBadge, "(edited)");
  assert.equal(getMessageEditLabels("zh-Hans").editedBadge, "(已编辑)");
  assert.equal(getMessageEditLabels("zh-CN").cancelEditAria, "取消编辑");
});

test("controller handles editChannelMessage, editDirectMessage, rollback, 409 refresh, in-place SSE edit, and onLag DM refresh", async () => {
  const requests: Array<{ method: string; url: string; body?: Record<string, unknown>; cache?: RequestCache }> = [];
  let patchMode: "ok" | "forbidden" | "deleted" = "ok";

  const transport = new LiveKitWebVoiceTransport({ roomFactory: makeRoomFactory() });
  const controller = new MumboWebClientController({
    transport,
    storage: new MemoryStorage(),
    fetchImpl: async (url, init) => {
      const urlStr = String(url);
      const method = init?.method ?? "GET";
      const body = init?.body ? (JSON.parse(String(init.body)) as Record<string, unknown>) : undefined;
      requests.push({ method, url: urlStr, body, cache: init?.cache });

      if (method === "PATCH") {
        if (patchMode === "forbidden") {
          return makeJsonResponse({ error: { code: "forbidden", message: "Not author" } }, 403);
        }
        if (patchMode === "deleted") {
          return makeJsonResponse({ error: { code: "message_deleted", message: "Deleted" } }, 409);
        }
        if (urlStr.includes("/direct-messages/")) {
          return makeJsonResponse({
            deduplicated: false,
            message: {
              id: "dm-1",
              seq: 2,
              client_msg_id: "c-dm-1",
              scope: "direct",
              sender_identity: "alice",
              recipient_identity: "bob",
              body: body?.body ?? "",
              format: "plain",
              created_at: "2026-12-24T12:00:00Z",
              edited_at: "2026-12-24T12:10:00Z",
            },
          });
        }
        return makeJsonResponse({
          deduplicated: false,
          message: {
            id: "ch-1",
            seq: 5,
            client_msg_id: "c-ch-1",
            scope: "channel",
            channel_id: "general",
            sender_identity: "alice",
            body: body?.body ?? "",
            format: "plain",
            created_at: "2026-12-24T12:00:00Z",
            edited_at: "2026-12-24T12:10:00Z",
          },
        });
      }

      if (urlStr.includes("/api/v1/channels/general/messages")) {
        return makeJsonResponse({ messages: [], has_more: false });
      }
      if (urlStr.includes("/api/v1/direct-messages/bob")) {
        return makeJsonResponse({ messages: [], has_more: false });
      }
      return makeJsonResponse({ channels: [], participants: [] });
    },
  });

  // Seed controller state minimally through internal test handles.
  const c = controller as unknown as {
    api: MumboAPIClient;
    activeJoinToken: string;
    state: typeof controller extends { getState: () => infer S } ? S : never;
    patch: (partial: Record<string, unknown>) => void;
    handlePublicEvent: (event: PublicEvent) => void;
  };
  c.api = new MumboAPIClient(
    "https://mumbo.example.test",
    (controller as unknown as { fetchImpl: typeof fetch }).fetchImpl,
  );
  c.activeJoinToken = "tok-alice";
  c.patch({
    serverUrl: "https://mumbo.example.test",
    serverConnected: true,
    identity: "alice",
    displayName: "Alice",
    selectedChannelId: "general",
    activeDirectPeer: "bob",
    messagesByChannel: {
      general: [
        makeEntry({
          id: "ch-1",
          channelId: "general",
          senderId: "alice",
          body: "Original @bob @all",
          mentionIdentities: ["bob"],
          mentionAll: true,
          seq: 5,
        }),
      ],
      other: [
        makeEntry({
          id: "ch-other",
          channelId: "other",
          senderId: "bob",
          body: "Bob post",
          seq: 1,
        }),
      ],
    },
    directMessagesByPeer: {
      bob: [
        makeEntry({
          id: "dm-1",
          channelId: "",
          variant: "pm",
          senderId: "alice",
          recipientIdentity: "bob",
          body: "Original DM",
          seq: 2,
        }),
      ],
    },
    unreadCountByChannel: { other: 0 },
    mentionUnreadCountByChannel: { other: 0 },
    unreadCountByPeer: { bob: 0 },
  });

  // Unchanged edit sends zero PATCH requests
  const noopRes = await controller.editChannelMessage("general", "ch-1", "  Original @bob @all  ");
  assert.equal(noopRes.ok, true);
  assert.equal(noopRes.unchanged, true);
  assert.equal(requests.filter((r) => r.method === "PATCH").length, 0);

  // Successful channel edit clears removed mentions
  const okCh = await controller.editChannelMessage("general", "ch-1", "Clean text", {
    mentionIdentities: [],
    mentionAll: false,
  });
  assert.equal(okCh.ok, true);
  const chMsg = controller.getState().messagesByChannel.general[0];
  assert.equal(chMsg.body, "Clean text");
  assert.equal(chMsg.editedAt, "2026-12-24T12:10:00Z");
  assert.equal(chMsg.mentionIdentities, undefined);
  assert.equal(chMsg.mentionAll, undefined);

  // Failed DM edit rolls back exact prior snapshot
  patchMode = "forbidden";
  const failDm = await controller.editDirectMessage("bob", "dm-1", "Should rollback");
  assert.equal(failDm.ok, false);
  assert.equal(failDm.status, 403);
  assert.equal(failDm.deleted, false);
  assert.equal(controller.getState().directMessagesByPeer.bob[0].body, "Original DM");
  assert.equal(controller.getState().directMessagesByPeer.bob[0].editedAt, undefined);

  // 409 message_deleted triggers history refresh and returns deleted: true
  patchMode = "deleted";
  requests.length = 0;
  const delCh = await controller.editChannelMessage("general", "ch-1", "Try edit deleted");
  assert.equal(delCh.ok, false);
  assert.equal(delCh.deleted, true);
  assert.equal(delCh.status, 409);
  await new Promise((r) => setTimeout(r, 15));
  assert.ok(requests.some((r) => r.method === "GET" && r.url.includes("/channels/general/messages")));

  // Successful DM edit sends no-store and omits mention_all
  patchMode = "ok";
  requests.length = 0;
  const okDm = await controller.editDirectMessage("bob", "dm-1", "Updated DM");
  assert.equal(okDm.ok, true);
  const dmPatch = requests.find((r) => r.method === "PATCH");
  assert.equal(dmPatch?.cache, "no-store");
  assert.equal("mention_all" in (dmPatch?.body ?? {}), false);
  assert.equal(controller.getState().directMessagesByPeer.bob[0].body, "Updated DM");

  // SSE message_updated in unfocused channel updates in place with ZERO unread/mention bump or toast
  const toastCountBefore = controller.getState().toasts.length;
  c.handlePublicEvent({
    id: 10,
    timestamp: "2026-12-24T12:12:00Z",
    type: "message_updated",
    channel_id: "other",
    message: {
      id: "ch-other",
      seq: 1,
      client_msg_id: "c-other",
      scope: "channel",
      channel_id: "other",
      sender_identity: "bob",
      body: "Bob post edited @alice @all",
      format: "plain",
      mention_identities: ["alice"],
      mention_all: true,
      created_at: "2026-12-24T12:00:00Z",
      edited_at: "2026-12-24T12:12:00Z",
    },
  });
  assert.equal(controller.getState().messagesByChannel.other[0].body, "Bob post edited @alice @all");
  assert.equal(controller.getState().unreadCountByChannel.other, 0);
  assert.equal(controller.getState().mentionUnreadCountByChannel.other, 0);
  assert.equal(controller.getState().toasts.length, toastCountBefore);

  // SSE direct_message_updated updates in place without bumping DM unread
  c.handlePublicEvent({
    id: 0,
    timestamp: "2026-12-24T12:13:00Z",
    type: "direct_message_updated",
    message: {
      id: "dm-1",
      seq: 2,
      client_msg_id: "c-dm-1",
      scope: "direct",
      sender_identity: "alice",
      recipient_identity: "bob",
      body: "Updated DM via SSE",
      format: "plain",
      created_at: "2026-12-24T12:00:00Z",
      edited_at: "2026-12-24T12:13:00Z",
    },
  });
  assert.equal(controller.getState().directMessagesByPeer.bob[0].body, "Updated DM via SSE");
  assert.equal(controller.getState().unreadCountByPeer.bob, 0);

  // Verify unauthorized third-party DM update is ignored with zero state change
  c.handlePublicEvent({
    id: 0,
    timestamp: "2026-12-24T12:14:00Z",
    type: "direct_message_updated",
    message: {
      id: "dm-1",
      seq: 2,
      client_msg_id: "c-dm-1",
      scope: "direct",
      sender_identity: "charlie",
      recipient_identity: "bob",
      body: "Hijacked DM",
      format: "plain",
      created_at: "2026-12-24T12:00:00Z",
      edited_at: "2026-12-24T12:14:00Z",
    },
  });
  assert.equal(controller.getState().directMessagesByPeer.bob[0].body, "Updated DM via SSE");
});

test("SSE onLag refreshes both active channel history and active DM history", async () => {
  const seenGets: string[] = [];
  const transport = new LiveKitWebVoiceTransport({ roomFactory: makeRoomFactory() });
  const controller = new MumboWebClientController({
    transport,
    storage: new MemoryStorage(),
    fetchImpl: async (url, init) => {
      const urlStr = String(url);
      if (urlStr.includes("/api/v1/events")) {
        return makeSseResponse([`event: lag\ndata: {"dropped":3}\n\n`]);
      }
      if ((init?.method ?? "GET") === "GET") {
        seenGets.push(urlStr);
      }
      if (urlStr.includes("/messages") || urlStr.includes("/direct-messages/")) {
        return makeJsonResponse({ messages: [], has_more: false });
      }
      return makeJsonResponse({ channels: [], participants: [] });
    },
  });

  const c = controller as unknown as {
    api: MumboAPIClient;
    activeJoinToken: string;
    patch: (partial: Record<string, unknown>) => void;
    startEventStream: (serverUrl: string, token: string | null) => void;
    stopEventStream: () => void;
  };
  c.api = new MumboAPIClient(
    "https://mumbo.example.test",
    (controller as unknown as { fetchImpl: typeof fetch }).fetchImpl,
  );
  c.activeJoinToken = "tok-alice";
  c.patch({
    serverUrl: "https://mumbo.example.test",
    serverConnected: true,
    identity: "alice",
    selectedChannelId: "general",
    activeDirectPeer: "bob",
  });
  c.startEventStream("https://mumbo.example.test", "tok-alice");
  await new Promise((r) => setTimeout(r, 60));
  c.stopEventStream();
  controller.dispose();

  assert.ok(seenGets.some((u) => u.includes("/api/v1/channels/general/messages")));
  assert.ok(seenGets.some((u) => u.includes("/api/v1/direct-messages/bob")));
});
