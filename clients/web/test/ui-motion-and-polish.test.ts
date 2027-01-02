import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

import {
  MAX_REACTIONS_PER_MESSAGE,
  MumboAPIClient,
  MumboEventStreamClient,
  PUBLIC_EVENT_TYPES,
  QUICK_REACTION_EMOJIS,
  isValidReactionEmoji,
  sanitizeMessageReactionsUpdatedPayload,
  sanitizeReactionSummaries,
  shouldAdvancePublicEventID,
} from "../src/index.ts";
import type { EventSourceLike, EventSourceListener, PublicEvent } from "../src/events.ts";
import {
  CHAT_AUTO_SCROLL_THRESHOLD_PX,
  CHAT_SCROLL_TO_BOTTOM_HIDE_THRESHOLD_PX,
  CHAT_SCROLL_TO_BOTTOM_SHOW_THRESHOLD_PX,
  applyOptimisticReactionToggle,
  applyPublicEvent,
  applyReactionUpdatedEvent,
  areChatGroupRowPropsEqual,
  computeScrollDistanceFromBottom,
  dtoToChatMessageEntry,
  getMessageActionsLabels,
  isMessageDeletableByUser,
  resolveDirectReactionPeerIdentity,
  resolveScrollToBottomState,
  resolveUnifiedMessageContextMenu,
} from "../src/app/state.ts";
import type { ChatGroupRowComparable, ChatMessageEntry } from "../src/app/state.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import { LiveKitWebVoiceTransport } from "../src/livekit-transport.ts";

const WEB_ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");
const REPO_ROOT = join(WEB_ROOT, "../..");

function makeEntry(overrides: Partial<ChatMessageEntry> = {}): ChatMessageEntry {
  return {
    id: "msg-1",
    channelId: "general",
    kind: "chat",
    senderId: "alice",
    senderName: "Alice",
    body: "Hello world",
    sentAtIso: "2026-12-27T12:00:00Z",
    status: "sent",
    seq: 1,
    ...overrides,
  };
}

class FakeEventSource implements EventSourceLike {
  onopen: ((event: unknown) => void) | null = null;
  onerror: ((event: unknown) => void) | null = null;
  onmessage: EventSourceListener | null = null;
  private readonly listeners = new Map<string, Set<EventSourceListener>>();

  addEventListener(type: string, listener: EventSourceListener): void {
    const set = this.listeners.get(type) ?? new Set<EventSourceListener>();
    set.add(listener);
    this.listeners.set(type, set);
  }

  close(): void {}

  emitOpen(): void {
    this.onopen?.({});
  }

  emitNamed(type: string, data: string, lastEventId?: string): void {
    for (const listener of this.listeners.get(type) ?? []) {
      listener({ type, data, lastEventId });
    }
  }
}

test("Issue #1063: computeScrollDistanceFromBottom and resolveScrollToBottomState hysteresis & auto-hide", () => {
  assert.equal(CHAT_SCROLL_TO_BOTTOM_HIDE_THRESHOLD_PX, CHAT_AUTO_SCROLL_THRESHOLD_PX);
  assert.equal(CHAT_SCROLL_TO_BOTTOM_SHOW_THRESHOLD_PX, 152);

  // Short / empty / non-finite timelines always report 0 distance and auto-hide.
  assert.equal(computeScrollDistanceFromBottom({ scrollHeight: 400, scrollTop: 0, clientHeight: 600 }), 0);
  assert.equal(computeScrollDistanceFromBottom({ scrollHeight: 600.8, scrollTop: 0, clientHeight: 600 }), 0);
  assert.equal(computeScrollDistanceFromBottom({ scrollHeight: 0, scrollTop: 0, clientHeight: 600 }), 0);
  assert.equal(computeScrollDistanceFromBottom({ scrollHeight: Number.NaN, scrollTop: 10, clientHeight: 600 }), 0);
  assert.equal(computeScrollDistanceFromBottom({ scrollHeight: 1200, scrollTop: 400, clientHeight: 600 }), 200);
  assert.equal(computeScrollDistanceFromBottom({ scrollHeight: 1200, scrollTop: 600, clientHeight: 600 }), 0);

  // Scroll up from bottom: stays hidden through deadband, reveals at >= 152px.
  assert.deepEqual(
    resolveScrollToBottomState(0, false, { currentlyShowing: false, hasMessages: true }),
    { locked: true, showButton: false },
  );
  assert.deepEqual(
    resolveScrollToBottomState(80, false, { currentlyShowing: false, hasMessages: true }),
    { locked: false, showButton: false },
  );
  assert.deepEqual(
    resolveScrollToBottomState(151, false, { currentlyShowing: false, hasMessages: true }),
    { locked: false, showButton: false },
  );
  assert.deepEqual(
    resolveScrollToBottomState(152, false, { currentlyShowing: false, hasMessages: true }),
    { locked: false, showButton: true },
  );

  // Scroll back down while visible: stays visible in deadband (25..151px), hides at <= 24px.
  assert.deepEqual(
    resolveScrollToBottomState(100, false, { currentlyShowing: true, hasMessages: true }),
    { locked: false, showButton: true },
  );
  assert.deepEqual(
    resolveScrollToBottomState(25, false, { currentlyShowing: true, hasMessages: true }),
    { locked: false, showButton: true },
  );
  assert.deepEqual(
    resolveScrollToBottomState(24, false, { currentlyShowing: true, hasMessages: true }),
    { locked: true, showButton: false },
  );
  assert.deepEqual(
    resolveScrollToBottomState(0, false, { currentlyShowing: true, hasMessages: true }),
    { locked: true, showButton: false },
  );

  // Short/empty content and programmatic jump ALWAYS force auto-hide even if previously visible.
  assert.deepEqual(
    resolveScrollToBottomState(500, false, { currentlyShowing: true, hasMessages: false }),
    { locked: true, showButton: false },
  );
  assert.deepEqual(
    resolveScrollToBottomState(500, false, {
      currentlyShowing: true,
      hasMessages: true,
      contentFitsInViewport: true,
    }),
    { locked: true, showButton: false },
  );
  assert.deepEqual(
    resolveScrollToBottomState(500, true, { currentlyShowing: true, hasMessages: true }),
    { locked: true, showButton: false },
  );
  assert.deepEqual(
    resolveScrollToBottomState(Number.NaN, false, { currentlyShowing: true, hasMessages: true }),
    { locked: true, showButton: false },
  );
});

test("Issue #1063: resolveUnifiedMessageContextMenu merges reactions, message actions, and image actions across all photo presentations", () => {
  // 1. Single image-only message (empty body, author): omits Copy Text, keeps Copy Image + Quick Reactions + Reply + Read By + Delete.
  const singleImageOnly = resolveUnifiedMessageContextMenu({
    entry: makeEntry({ body: "", attachmentIds: ["att_0123456789abcdef0123456789abcdef"] }),
    selfIdentity: "alice",
    hasReactionCallback: true,
    hasReplyCallback: true,
    hasEditCallback: true,
    hasDeleteCallback: true,
    photo: {
      attachmentId: "att_0123456789abcdef0123456789abcdef",
      isExpired: false,
      canCopyImage: true,
      canOpenQuickLook: true,
      layoutToggle: null,
    },
  });
  assert.deepEqual(singleImageOnly.quickReactionEmojis, QUICK_REACTION_EMOJIS);
  assert.equal(singleImageOnly.showsMoreEmoji, true);
  assert.equal(singleImageOnly.showsReply, true);
  assert.equal(singleImageOnly.showsEdit, false, "Empty-body image message is not text-editable");
  assert.equal(singleImageOnly.showsReadBy, true);
  assert.equal(singleImageOnly.showsDelete, true);
  assert.equal(singleImageOnly.copyTextAction.kind, "none", "Empty body omits Copy Text");
  assert.equal(singleImageOnly.showsCopyImage, true);
  assert.equal(singleImageOnly.showsOpenInQuickLook, true);
  assert.equal(singleImageOnly.layoutToggle, null);
  assert.equal(singleImageOnly.hasMessageActions, true);
  assert.equal(singleImageOnly.hasImageActions, true);

  // 2. Multi-image stack with caption (author): includes BOTH Copy Text and Copy Image + Show as Grid + Edit + Delete.
  const captionedStack = resolveUnifiedMessageContextMenu({
    entry: makeEntry({
      body: "Weekend photos",
      attachmentIds: [
        "att_0123456789abcdef0123456789abcdef",
        "att_fedcba9876543210fedcba9876543210",
      ],
    }),
    selfIdentity: "alice",
    locale: "en",
    hasReactionCallback: true,
    hasReplyCallback: true,
    hasEditCallback: true,
    hasDeleteCallback: true,
    photo: {
      attachmentId: "att_0123456789abcdef0123456789abcdef",
      isExpired: false,
      canCopyImage: true,
      canOpenQuickLook: true,
      layoutToggle: "show_as_grid",
    },
  });
  assert.deepEqual(captionedStack.copyTextAction, {
    kind: "copy_message",
    label: "Copy Text",
    text: "Weekend photos",
  });
  assert.equal(captionedStack.showsEdit, true);
  assert.equal(captionedStack.showsDelete, true);
  assert.equal(captionedStack.showsCopyImage, true);
  assert.equal(captionedStack.showsOpenInQuickLook, true);
  assert.equal(captionedStack.layoutToggle, "show_as_grid");

  // 3. Multi-image grid tile from peer (non-moderator): Show as Stack + Reactions + Reply + Read By; no Edit or Delete.
  const peerGrid = resolveUnifiedMessageContextMenu({
    entry: makeEntry({ senderId: "bob", body: "" }),
    selfIdentity: "alice",
    hasReactionCallback: true,
    hasReplyCallback: true,
    hasEditCallback: true,
    hasDeleteCallback: true,
    canManageChannelMessages: false,
    photo: {
      attachmentId: "att_0123456789abcdef0123456789abcdef",
      isExpired: false,
      canCopyImage: true,
      canOpenQuickLook: true,
      layoutToggle: "show_as_stack",
    },
  });
  assert.equal(peerGrid.showsReply, true);
  assert.equal(peerGrid.showsReadBy, true);
  assert.equal(peerGrid.showsEdit, false);
  assert.equal(peerGrid.showsDelete, false);
  assert.equal(peerGrid.layoutToggle, "show_as_stack");
  assert.deepEqual(peerGrid.quickReactionEmojis, QUICK_REACTION_EMOJIS);

  // 4. Moderator manage_messages applies strictly to channels, NEVER to direct messages.
  const modChannel = resolveUnifiedMessageContextMenu({
    entry: makeEntry({ senderId: "bob", body: "" }),
    selfIdentity: "alice",
    isDirectMode: false,
    canManageChannelMessages: true,
    hasDeleteCallback: true,
  });
  assert.equal(modChannel.showsDelete, true);
  assert.equal(modChannel.showsEdit, false);

  const modDm = resolveUnifiedMessageContextMenu({
    entry: makeEntry({ senderId: "bob", variant: "pm", body: "" }),
    selfIdentity: "alice",
    isDirectMode: true,
    canManageChannelMessages: true,
    hasDeleteCallback: true,
  });
  assert.equal(modDm.showsDelete, false);

  // 5. Expired image hides Copy Image / Open in Quick Look while preserving reactions, Reply, Read By, and Delete.
  const expiredImage = resolveUnifiedMessageContextMenu({
    entry: makeEntry({ body: "" }),
    selfIdentity: "alice",
    hasReactionCallback: true,
    hasReplyCallback: true,
    hasDeleteCallback: true,
    photo: {
      attachmentId: "att_0123456789abcdef0123456789abcdef",
      isExpired: true,
      canCopyImage: false,
      canOpenQuickLook: false,
      layoutToggle: null,
    },
  });
  assert.equal(expiredImage.showsCopyImage, false);
  assert.equal(expiredImage.showsOpenInQuickLook, false);
  assert.equal(expiredImage.hasImageActions, false);
  assert.deepEqual(expiredImage.quickReactionEmojis, QUICK_REACTION_EMOJIS);
  assert.equal(expiredImage.showsMoreEmoji, true);
  assert.equal(expiredImage.showsReply, true);
  assert.equal(expiredImage.showsDelete, true);

  // 6. Deleted tombstone exposes zero message actions.
  const deleted = resolveUnifiedMessageContextMenu({
    entry: makeEntry({ deletedAt: "2026-12-27T12:05:00Z", body: "" }),
    selfIdentity: "alice",
    hasReactionCallback: true,
    hasReplyCallback: true,
    hasEditCallback: true,
    hasDeleteCallback: true,
  });
  assert.equal(deleted.hasMessageActions, false);
  assert.equal(deleted.quickReactionEmojis.length, 0);

  // Bilingual labels sanity check.
  assert.equal(getMessageActionsLabels("en").copyImageMenuItem, "Copy Image");
  assert.equal(getMessageActionsLabels("zh-Hans").copyImageMenuItem, "复制图片");
});

test("Issue #1063: reaction emoji validation, optimistic toggle, SSE reconciliation, and fail-closed DM scoping", () => {
  assert.equal(isValidReactionEmoji("👍"), true);
  assert.equal(isValidReactionEmoji("❤️"), true);
  assert.equal(isValidReactionEmoji("👨‍👩‍👧‍👦"), true);
  assert.equal(isValidReactionEmoji("🇺🇸"), true);
  assert.equal(isValidReactionEmoji("1️⃣"), true);
  assert.equal(isValidReactionEmoji(""), false);
  assert.equal(isValidReactionEmoji("hello"), false);
  assert.equal(isValidReactionEmoji("👍 ❤️"), false);
  assert.equal(isValidReactionEmoji("👍👍"), false);
  assert.equal(isValidReactionEmoji("👍".repeat(20)), false);

  // Optimistic toggle add -> remove -> cap at 20.
  const added = applyOptimisticReactionToggle(undefined, "🔥");
  assert.equal(added.action, "add");
  assert.deepEqual(added.nextReactions, [{ emoji: "🔥", count: 1, reacted_by_me: true }]);

  const removed = applyOptimisticReactionToggle(added.nextReactions, "🔥");
  assert.equal(removed.action, "remove");
  assert.deepEqual(removed.nextReactions, []);

  const fullList = Array.from({ length: MAX_REACTIONS_PER_MESSAGE }, (_, i) => ({
    emoji: String.fromCodePoint(0x1f600 + i),
    count: 1,
    reacted_by_me: false,
  }));
  const overCap = applyOptimisticReactionToggle(fullList, "🚀");
  assert.equal(overCap.limitExceeded, true);
  assert.equal(overCap.nextReactions.length, MAX_REACTIONS_PER_MESSAGE);

  // SSE reaction update preserves viewer's own reacted_by_me when another actor reacts.
  const afterPeerReact = applyReactionUpdatedEvent(
    [{ emoji: "👍", count: 1, reacted_by_me: true }],
    {
      message_id: "m1",
      scope: "channel",
      channel_id: "general",
      emoji: "👍",
      count: 2,
      actor: "bob",
      action: "added",
      updated_at: "2026-12-27T12:00:00Z",
    },
    "alice",
  );
  assert.deepEqual(afterPeerReact, [{ emoji: "👍", count: 2, reacted_by_me: true }]);

  const afterSelfRemove = applyReactionUpdatedEvent(
    afterPeerReact,
    {
      message_id: "m1",
      scope: "channel",
      channel_id: "general",
      emoji: "👍",
      count: 1,
      actor: "alice",
      action: "removed",
      updated_at: "2026-12-27T12:00:05Z",
    },
    "alice",
  );
  assert.deepEqual(afterSelfRemove, [{ emoji: "👍", count: 1, reacted_by_me: false }]);

  // Fail-closed DM peer resolution.
  assert.equal(
    resolveDirectReactionPeerIdentity(
      {
        message_id: "dm-1",
        scope: "direct",
        peer_identity: "bob",
        emoji: "❤️",
        count: 1,
        actor: "alice",
        action: "added",
        updated_at: "2026-12-27T12:00:00Z",
      },
      "alice",
    ),
    "bob",
  );
  assert.equal(
    resolveDirectReactionPeerIdentity(
      {
        message_id: "dm-1",
        scope: "direct",
        peer_identity: "alice",
        emoji: "❤️",
        count: 1,
        actor: "bob",
        action: "added",
        updated_at: "2026-12-27T12:00:00Z",
      },
      "alice",
    ),
    "bob",
  );
  assert.equal(
    resolveDirectReactionPeerIdentity(
      {
        message_id: "dm-1",
        scope: "direct",
        peer_identity: "charlie",
        emoji: "❤️",
        count: 1,
        actor: "bob",
        action: "added",
        updated_at: "2026-12-27T12:00:00Z",
      },
      "alice",
    ),
    null,
  );

  // Fixture compliance & SSE cursor protection.
  const fixture = JSON.parse(
    readFileSync(join(REPO_ROOT, "protocol/fixtures/sse_message_reactions_updated.json"), "utf8"),
  ) as PublicEvent;
  assert.ok(PUBLIC_EVENT_TYPES.includes("message_reactions_updated"));
  assert.ok(PUBLIC_EVENT_TYPES.includes("message_deleted"));
  assert.ok(PUBLIC_EVENT_TYPES.includes("direct_message_deleted"));
  const sanitizedFixture = sanitizeMessageReactionsUpdatedPayload(fixture.reaction);
  assert.equal(sanitizedFixture?.message_id, "msg-1001");
  assert.equal(sanitizedFixture?.emoji, "👍");
  assert.equal(shouldAdvancePublicEventID({ id: 17, type: "message_reactions_updated", reaction: sanitizedFixture ?? undefined }, "17"), true);
  assert.equal(
    shouldAdvancePublicEventID(
      {
        id: 0,
        type: "message_reactions_updated",
        reaction: { ...sanitizedFixture!, scope: "direct", peer_identity: "bob" },
      },
      "99",
    ),
    false,
  );
  assert.equal(shouldAdvancePublicEventID({ id: 0, type: "direct_message_deleted" }, "99"), false);

  // EventSource parses fixture & direct_message_deleted without advancing cursor for DM frames.
  const created: FakeEventSource[] = [];
  const events: PublicEvent[] = [];
  const stream = new MumboEventStreamClient({
    baseUrl: "https://mumbo.example.test",
    eventSourceFactory: () => {
      const es = new FakeEventSource();
      created.push(es);
      return es;
    },
    onEvent: (ev) => events.push(ev),
  });
  stream.start();
  created[0].emitOpen();
  created[0].emitNamed("message_reactions_updated", JSON.stringify(fixture), "17");
  assert.equal(stream.getLastEventId(), "17");
  created[0].emitNamed(
    "direct_message_deleted",
    JSON.stringify({
      id: 0,
      timestamp: "2026-12-27T03:06:00Z",
      type: "direct_message_deleted",
      message: {
        id: "dm-5",
        seq: 5,
        client_msg_id: "c-5",
        scope: "direct",
        sender_identity: "bob",
        recipient_identity: "alice",
        body: "",
        format: "plain",
        created_at: "2026-12-27T03:00:00Z",
        deleted_at: "2026-12-27T03:06:00Z",
      },
    }),
    "999",
  );
  assert.equal(stream.getLastEventId(), "17");
  assert.equal(events.length, 2);
  stream.stop();

  // applyPublicEvent maps message_reactions_updated & message_deleted cleanly.
  const applied = applyPublicEvent([], [], fixture, undefined, "alice");
  assert.equal(applied.messageReactionsUpdated?.message_id, "msg-1001");

  // DTO conversion preserves reply_to_id and reactions, and drops them on tombstone.
  const dtoEntry = dtoToChatMessageEntry(
    {
      id: "m-2",
      seq: 2,
      client_msg_id: "c-2",
      scope: "channel",
      channel_id: "general",
      sender_identity: "alice",
      body: "Replying",
      format: "plain",
      reply_to_id: "m-1",
      reactions: sanitizeReactionSummaries([{ emoji: "🎉", count: 3, reacted_by_me: true }]),
      created_at: "2026-12-27T12:00:00Z",
    },
    "general",
  );
  assert.equal(dtoEntry.replyToId, "m-1");
  assert.deepEqual(dtoEntry.reactions, [{ emoji: "🎉", count: 3, reacted_by_me: true }]);
  assert.equal(isMessageDeletableByUser(dtoEntry, "alice"), true);

  // Memoized ChatGroupRow comparator detects reaction changes.
  const rowBase: ChatGroupRowComparable = {
    group: {
      key: "g1",
      kind: "chat",
      senderId: "alice",
      senderName: "Alice",
      isSelf: true,
      timeSeparatorLabel: null,
      items: [
        {
          entry: dtoEntry,
          showTimestamp: false,
          timeLabel: "12:00",
          position: "single",
          showsTail: true,
          effectiveShowsTail: true,
          isLatestSentOutgoing: true,
        },
      ],
    },
    isDirectMode: false,
    selfIdentity: "alice",
    locale: "en",
    cacheEpoch: 0,
    retentionSeconds: null,
    isVoiceCallActive: true,
    isDeafened: false,
    ignoredIdentities: [],
    displayNameByIdentity: {},
    presenceAvatarUrlByIdentity: {},
    attachmentsById: {},
    originalDownloadStatesById: {},
    watermarksByMessageId: {},
    channelReadCursors: [],
    directPeerReceiptsByPeer: {},
    participants: [],
    historySenderNames: {},
  };
  assert.equal(areChatGroupRowPropsEqual(rowBase, { ...rowBase }), true);
  const mutatedEntry: ChatMessageEntry = {
    ...dtoEntry,
    reactions: [{ emoji: "🎉", count: 4, reacted_by_me: true }],
  };
  assert.equal(
    areChatGroupRowPropsEqual(rowBase, {
      ...rowBase,
      group: {
        ...rowBase.group,
        items: [{ ...rowBase.group.items[0], entry: mutatedEntry }],
      },
    }),
    false,
  );
});

test("Issue #1063: MumboAPIClient & controller reaction/delete optimistic updates, rollback, and SSE sync", async () => {
  const requests: Array<{ method: string; url: string; cache?: RequestCache }> = [];
  let failNext = false;

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = String(input);
    const method = init?.method ?? "GET";
    requests.push({ method, url, cache: init?.cache });
    if (failNext) {
      failNext = false;
      return new Response(
        JSON.stringify({ error: { code: "reaction_limit_exceeded", message: "Too many reactions" } }),
        { status: 409, headers: { "Content-Type": "application/json" } },
      );
    }
    if (url.includes("/reactions/")) {
      return new Response(
        JSON.stringify({
          message_id: "img-msg-1",
          scope: url.includes("/direct-messages/") ? "direct" : "channel",
          channel_id: url.includes("/direct-messages/") ? undefined : "general",
          emoji: "👍",
          count: method === "PUT" ? 1 : 0,
          action: method === "PUT" ? "added" : "removed",
          changed: true,
          reactions: method === "PUT" ? [{ emoji: "👍", count: 1, reacted_by_me: true }] : [],
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    if (method === "DELETE") {
      return new Response(
        JSON.stringify({
          already_deleted: false,
          message: {
            id: "img-msg-1",
            seq: 1,
            client_msg_id: "c-1",
            scope: url.includes("/direct-messages/") ? "direct" : "channel",
            channel_id: url.includes("/direct-messages/") ? undefined : "general",
            sender_identity: "alice",
            recipient_identity: url.includes("/direct-messages/") ? "bob" : undefined,
            body: "",
            format: "plain",
            created_at: "2026-12-27T12:00:00Z",
            deleted_at: "2026-12-27T12:05:00Z",
          },
        }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    }
    return new Response("{}", { status: 404 });
  };

  const api = new MumboAPIClient("https://mumbo.example.test", fetchImpl);
  await api.addDirectMessageReaction("bob", "dm-1", "👍", "tok-1");
  assert.equal(requests[0].method, "PUT");
  assert.equal(requests[0].cache, "no-store");
  assert.ok(requests[0].url.endsWith(`/api/v1/direct-messages/bob/messages/dm-1/reactions/${encodeURIComponent("👍")}`));

  const transport = new LiveKitWebVoiceTransport({
    roomFactory: {
      createRoom: () => {
        throw new Error("unused in unit test");
      },
    },
  });
  const controller = new MumboWebClientController({ transport, fetchImpl });
  const c = controller as unknown as {
    api: MumboAPIClient;
    activeJoinToken: string;
    patch: (partial: Record<string, unknown>) => void;
    handlePublicEvent: (ev: PublicEvent) => void;
  };
  c.api = api;
  c.activeJoinToken = "tok-alice";
  c.patch({
    serverUrl: "https://mumbo.example.test",
    serverConnected: true,
    identity: "alice",
    selectedChannelId: "general",
    messagesByChannel: {
      general: [
        makeEntry({
          id: "img-msg-1",
          body: "",
          attachmentIds: ["att_0123456789abcdef0123456789abcdef"],
        }),
      ],
    },
    unreadCountByChannel: { general: 0 },
  });

  // React to image-only message -> persists reaction pills.
  const okReact = await controller.toggleChannelMessageReaction("general", "img-msg-1", "👍");
  assert.equal(okReact.ok, true);
  assert.deepEqual(controller.getState().messagesByChannel.general[0].reactions, [
    { emoji: "👍", count: 1, reacted_by_me: true },
  ]);

  // 409 error rolls back optimistic reaction and surfaces toast.
  failNext = true;
  const failedReact = await controller.toggleChannelMessageReaction("general", "img-msg-1", "🔥");
  assert.equal(failedReact.ok, false);
  assert.equal(failedReact.status, 409);
  assert.deepEqual(controller.getState().messagesByChannel.general[0].reactions, [
    { emoji: "👍", count: 1, reacted_by_me: true },
  ]);

  // SSE peer reaction updates count while preserving self reacted_by_me and zero unread bump.
  c.handlePublicEvent({
    id: 21,
    timestamp: "2026-12-27T12:01:00Z",
    type: "message_reactions_updated",
    channel_id: "general",
    reaction: {
      message_id: "img-msg-1",
      scope: "channel",
      channel_id: "general",
      emoji: "👍",
      count: 2,
      actor: "bob",
      action: "added",
      updated_at: "2026-12-27T12:01:00Z",
    },
  });
  assert.deepEqual(controller.getState().messagesByChannel.general[0].reactions, [
    { emoji: "👍", count: 2, reacted_by_me: true },
  ]);
  assert.equal(controller.getState().unreadCountByChannel.general, 0);

  // Delete image-only message -> clears attachments and reactions into tombstone.
  const deleted = await controller.deleteChannelMessage("general", "img-msg-1");
  assert.equal(deleted.ok, true);
  const tomb = controller.getState().messagesByChannel.general[0];
  assert.ok(tomb.deletedAt);
  assert.equal(tomb.body, "");
  assert.equal(tomb.attachmentIds, undefined);
  assert.equal(tomb.reactions, undefined);
  controller.dispose();
});

test("Issue #1063 static UI, borderless sticky pill, scroll-to-bottom enter/exit, image menu, and motion parity", () => {
  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  const photoSrc = readFileSync(join(WEB_ROOT, "src/app/PhotoStackView.tsx"), "utf8");
  const appSrc = readFileSync(join(WEB_ROOT, "src/app/App.tsx"), "utf8");
  const treeSrc = readFileSync(join(WEB_ROOT, "src/app/ChannelTreePane.tsx"), "utf8");
  const mixSrc = readFileSync(join(WEB_ROOT, "src/app/AudioMixUI.tsx"), "utf8");
  const cssSrc = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");

  // 1. Borderless, timestamp-free sticky sender ID pill (preserving 15m separators & swipe timestamps).
  assert.equal(chatSrc.includes("chat-sender-time"), false, ".chat-sender must not render inline timestamp");
  assert.ok(chatSrc.includes("chat-time-separator"), "Centered 15-minute time separators must remain");
  assert.ok(chatSrc.includes("chat-hover-time"), "Left-swipe/hover per-message timestamps must remain");
  assert.equal(cssSrc.includes("--chat-sender-sticky-border"), false, "Sticky pill border token must be removed");
  assert.equal(cssSrc.includes(".chat-sender-time"), false, "Unused .chat-sender-time rule must be removed");
  const senderRule = cssSrc.match(/\.chat-sender\s*\{[^}]*\}/)?.[0] ?? "";
  assert.match(senderRule, /border\s*:\s*none\s*;/);
  assert.equal(/1px\s+solid/i.test(senderRule), false);
  assert.match(cssSrc, /--chat-sender-sticky-shadow:\s*0 3px 8px rgba\(0, 0, 0, 0\.12\);/);
  assert.match(cssSrc, /--chat-sender-sticky-shadow:\s*none;/);

  // 2. Jump-to-bottom auto-hide hardening & mounted enter/exit animation.
  assert.ok(chatSrc.includes("computeScrollDistanceFromBottom"));
  assert.ok(chatSrc.includes("recomputeScrollToBottom"));
  assert.ok(chatSrc.includes("observer.observe(scrollContentRef.current)"));
  assert.ok(chatSrc.includes('data-visible={isScrollButtonVisible ? "true" : "false"}'));
  assert.ok(chatSrc.includes('class="chat-scroll-badge"'));
  assert.equal(cssSrc.includes("@keyframes mumbo-jump-btn-in"), false, "Replace appear-only keyframe with enter/exit transition");
  assert.ok(cssSrc.includes('.chat-scroll-to-bottom[data-visible="true"]'));
  assert.ok(cssSrc.includes('.chat-scroll-badge[data-visible="true"]'));

  // 3. Unified image message context menu & reactions below image-only messages.
  assert.ok(photoSrc.includes("onPhotoContextMenu"));
  assert.ok(chatSrc.includes("onPhotoContextMenu={canInspectMessage ? onPhotoContextMenuOpen : undefined}"));
  assert.ok(chatSrc.includes("resolveUnifiedMessageContextMenu("));
  assert.ok(chatSrc.includes("chat-quick-reactions-bar"));
  assert.ok(chatSrc.includes("chat-reactions-row"));
  assert.ok(chatSrc.includes("chat-reaction-picker-popover"));
  assert.ok(chatSrc.includes("chat-reply-banner"));
  assert.ok(chatSrc.includes("chat-reply-quote"));
  assert.ok(chatSrc.includes("reply-target-highlight"));

  // 4. Control & component motion tokens, reduced-motion gating, zero per-row blur, zero CDN.
  for (const token of [
    "--motion-floating-dur",
    "--motion-banner-dur",
    "--motion-badge-dur",
    "--motion-press-dur",
    "--motion-selection-dur",
    "--motion-crossfade-dur",
    "--motion-reduced-dur",
  ]) {
    assert.ok(cssSrc.includes(token), `Missing motion CSS token ${token}`);
  }
  assert.ok(appSrc.includes('class="toolbar-icon-btn state-hangup"'));
  assert.ok(appSrc.includes('data-visible={inVoice ? "true" : "false"}'));
  assert.ok(treeSrc.includes('chevron-btn${hasChildren ? "" : " hidden"}${isExpanded ? " expanded" : ""}'));
  assert.ok(treeSrc.includes('dm-section-chevron${!state.directSectionCollapsed ? " expanded" : ""}'));
  assert.ok(treeSrc.includes('class="channel-children"'));
  assert.ok(mixSrc.includes('class="audio-mix-badge-content"'));

  // Zero per-row backdrop-filter on new Tier-3 scrolling selectors.
  for (const sel of [
    ".chat-reactions-row",
    ".chat-reaction-pill",
    ".chat-reaction-add-btn",
    ".chat-reply-quote",
    ".chat-bubble.deleted",
    ".audio-mix-badge",
    ".channel-children",
  ]) {
    const rule = cssSrc.match(new RegExp(`${sel.replace(/\./g, "\\.")}\\s*\\{[^}]*\\}`))?.[0] ?? "";
    assert.equal(/backdrop-filter/i.test(rule), false, `${sel} must not mount backdrop-filter`);
  }

  for (const src of [chatSrc, photoSrc, appSrc, treeSrc, mixSrc, cssSrc]) {
    assert.equal(/https?:\/\//i.test(src), false, "Web UI sources must remain strictly zero-CDN");
  }
});
