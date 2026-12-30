import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

import {
  BLANK_AREA_INTERACTIVE_SELECTOR,
  CHAT_HOVER_BUBBLE_MAX_WIDTH_RATIO,
  CHAT_HOVER_TIMESTAMP_DELAY_MS,
  IMESSAGE_BUBBLE_METRICS,
  IMESSAGE_PHOTO_STACK_METRICS,
  INITIAL_WHEEL_FLIP_STATE,
  QUICK_LOOK_METRICS,
  TYPING_UI_TOKENS,
  TypingComposerEmitter,
  bubbleShowsTail,
  clampContextMenuPosition,
  clampStackIndex,
  clampTimestampSwipeOffset,
  classifyClipboardPaste,
  computeBubblePosition,
  computeQuickLookContentSize,
  computeQuickLookFrameSize,
  resolveMessageTails,
  computeQuickLookMorphOrigin,
  computeScrollEdgeOpacities,
  cycleStackIndex,
  formatTimeSeparatorLabel,
  formatTypingSummary,
  formatUnreadBadgeCount,
  getBubbleCornerRadii,
  getPhotoStackLayerTransform,
  getVisibleStackLayers,
  nextStackInteractionLockAfterDragEnd,
  reducePhotoStackWheelFlip,
  sampleCornerPatchGradient,
  shouldAllowTimelineSwipeStart,
  shouldBlockQuickLookSpaceKey,
  shouldBlurOnBlankAreaClick,
  shouldCommitStackSwipe,
  shouldEngageStackDrag,
  shouldHandleGalleryKey,
  shouldInsertTimeSeparator,
  shouldShowInlineSendButton,
  shouldTrackTimestampSwipe,
  sliceTypingAvatarStack,
  validateSendFileSelection,
} from "../src/app/imessage.ts";
import type { TypingTarget } from "../src/app/imessage.ts";
import { groupChatMessages, shouldShowChatSenderHeader } from "../src/app/state.ts";
import type { ChatMessageEntry } from "../src/app/state.ts";

const WEB_ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

test("bubble grouping positions, corner radii (LTR/RTL), and tail suppression match Apple spec", () => {
  assert.equal(computeBubblePosition(0, 0), "single");
  assert.equal(computeBubblePosition(0, 1), "single");
  assert.equal(computeBubblePosition(0, 3), "first");
  assert.equal(computeBubblePosition(1, 3), "middle");
  assert.equal(computeBubblePosition(2, 3), "last");

  assert.equal(bubbleShowsTail("single"), true);
  assert.equal(bubbleShowsTail("first"), false);
  assert.equal(bubbleShowsTail("middle"), false);
  assert.equal(bubbleShowsTail("last"), true);

  // Tail suppressed when followed by attachments in the same message.
  // Attachments sit above the text: the text bubble owns the tail whenever it exists.
  assert.deepEqual(resolveMessageTails("single", true), { showsTextTail: true, showsImageTail: false });
  assert.deepEqual(resolveMessageTails("last", true), { showsTextTail: true, showsImageTail: false });
  assert.deepEqual(resolveMessageTails("last", false), { showsTextTail: true, showsImageTail: true });
  assert.deepEqual(resolveMessageTails("middle", false), { showsTextTail: false, showsImageTail: false });

  // Incoming (.leading, LTR) uniform 18px corner matrix (iMessage v2)
  assert.deepEqual(getBubbleCornerRadii("single", false), { topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 });
  assert.deepEqual(getBubbleCornerRadii("first", false), { topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 });
  assert.deepEqual(getBubbleCornerRadii("middle", false), { topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 });
  assert.deepEqual(getBubbleCornerRadii("last", false), { topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 });

  // Outgoing (.trailing, LTR) uniform 18px corner matrix (iMessage v2)
  assert.deepEqual(getBubbleCornerRadii("single", true), { topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 });
  assert.deepEqual(getBubbleCornerRadii("first", true), { topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 });
  assert.deepEqual(getBubbleCornerRadii("middle", true), { topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 });
  assert.deepEqual(getBubbleCornerRadii("last", true), { topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 });

  // RTL uniform 18px corner matrix (iMessage v2)
  assert.deepEqual(getBubbleCornerRadii("first", true, true), { topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 });
  assert.deepEqual(getBubbleCornerRadii("middle", false, true), { topLeft: 18, topRight: 18, bottomLeft: 18, bottomRight: 18 });
});

test("time separators insert on first message, >= 15 min gap, and day changes", () => {
  assert.equal(shouldInsertTimeSeparator(null, "2026-12-25T10:00:00"), true);
  assert.equal(shouldInsertTimeSeparator("2026-12-25T10:00:00", "2026-12-25T10:14:59"), false);
  assert.equal(shouldInsertTimeSeparator("2026-12-25T10:00:00", "2026-12-25T10:15:00"), true);
  assert.equal(shouldInsertTimeSeparator("2026-12-25T23:55:00", "2026-12-26T00:02:00"), true);

  const now = new Date(2026, 11, 25, 18, 0, 0);
  const todayIso = new Date(2026, 11, 25, 9, 5, 0).toISOString();
  const yesterdayIso = new Date(2026, 11, 24, 21, 30, 0).toISOString();
  const threeDaysAgoIso = new Date(2026, 11, 22, 14, 15, 0).toISOString();
  const oldIso = new Date(2026, 10, 3, 8, 45, 0).toISOString();

  assert.equal(formatTimeSeparatorLabel(todayIso, now), "Today 09:05");
  assert.equal(formatTimeSeparatorLabel(yesterdayIso, now), "Yesterday 21:30");
  assert.equal(formatTimeSeparatorLabel(threeDaysAgoIso, now), "Tuesday 14:15");
  assert.equal(formatTimeSeparatorLabel(oldIso, now), "Nov 3, 08:45");
});

test("groupChatMessages computes positions, tail suppression, separators, variants, and Delivered marker", () => {
  const now = new Date(2026, 11, 25, 15, 0, 0);
  const entries: ChatMessageEntry[] = [
    {
      id: "m1",
      channelId: "lobby",
      kind: "chat",
      senderId: "maya",
      senderName: "Maya",
      body: "First",
      sentAtIso: new Date(2026, 11, 25, 10, 0, 0).toISOString(),
      status: "sent",
      variant: "friend",
    },
    {
      id: "m2",
      channelId: "lobby",
      kind: "chat",
      senderId: "maya",
      senderName: "Maya",
      body: "Second",
      sentAtIso: new Date(2026, 11, 25, 10, 1, 0).toISOString(),
      status: "sent",
      variant: "friend",
    },
    {
      id: "m3",
      channelId: "lobby",
      kind: "chat",
      senderId: "maya",
      senderName: "Maya",
      body: "After 20 min gap",
      sentAtIso: new Date(2026, 11, 25, 10, 21, 0).toISOString(),
      status: "sent",
      variant: "pm",
    },
    {
      id: "m4",
      channelId: "lobby",
      kind: "chat",
      senderId: "me",
      senderName: "Me",
      body: "Sent with image",
      attachmentIds: ["att_0123456789abcdef0123456789abcdef"],
      sentAtIso: new Date(2026, 11, 25, 10, 22, 0).toISOString(),
      status: "sent",
    },
    {
      id: "m5",
      channelId: "lobby",
      kind: "chat",
      senderId: "me",
      senderName: "Me",
      body: "Latest sent",
      sentAtIso: new Date(2026, 11, 25, 10, 23, 0).toISOString(),
      status: "sent",
    },
    {
      id: "m6",
      channelId: "lobby",
      kind: "chat",
      senderId: "me",
      senderName: "Me",
      body: "Still sending",
      sentAtIso: new Date(2026, 11, 25, 10, 23, 5).toISOString(),
      status: "pending",
    },
  ];

  const groups = groupChatMessages(entries, "me", now);
  assert.equal(groups.length, 3);
  assert.equal(groups[0].timeSeparatorLabel, "Today 10:00");
  assert.equal(groups[0].items[0].position, "first");
  assert.equal(groups[0].items[0].effectiveShowsTail, false);
  assert.equal(groups[0].items[1].position, "last");
  assert.equal(groups[0].items[1].effectiveShowsTail, true);

  // Gap >= 15 min creates new group with centered separator
  assert.equal(groups[1].timeSeparatorLabel, "Today 10:21");
  assert.equal(groups[1].items[0].position, "single");

  // Outgoing group: only the last message has a tail, Delivered only on latest sent
  assert.equal(groups[2].isSelf, true);
  assert.equal(groups[2].items[0].position, "first");
  assert.equal(groups[2].items[0].effectiveShowsTail, false);
  assert.equal(groups[2].items[0].isLatestSentOutgoing, false);
  assert.equal(groups[2].items[1].position, "middle");
  assert.equal(groups[2].items[1].isLatestSentOutgoing, true);
  assert.equal(groups[2].items[2].position, "last");
  assert.equal(groups[2].items[2].isLatestSentOutgoing, false);
});

test("groupChatMessages enforces unified 15m/day/sender/system/variant/recipientIdentity boundaries and header visibility", () => {
  const now = new Date(2026, 11, 26, 12, 0, 0);
  const msg = (
    id: string,
    sentAt: Date,
    overrides: Partial<ChatMessageEntry> = {},
  ): ChatMessageEntry => ({
    id,
    channelId: "lobby",
    kind: "chat",
    senderId: "maya",
    senderName: "Maya",
    body: id,
    sentAtIso: sentAt.toISOString(),
    status: "sent",
    ...overrides,
  });

  const boundaryEntries: ChatMessageEntry[] = [
    // Same local calendar day, 899s (14m59s) apart -> merges into 1 group.
    msg("m1", new Date(2026, 11, 25, 23, 25, 0)),
    msg("m2", new Date(2026, 11, 25, 23, 39, 59)),
    // Exact 900s (15m00s) gap from m2 -> splits into new group with time separator.
    msg("m3", new Date(2026, 11, 25, 23, 54, 59)),
    // Local calendar-day change (421s < 15m across midnight) -> splits with separator.
    msg("m4", new Date(2026, 11, 26, 0, 2, 0)),
    // System event pill breaks surrounding messages from same sender.
    msg("sys1", new Date(2026, 11, 26, 0, 3, 0), {
      kind: "system",
      senderId: "system",
      senderName: "System",
      body: "Maya moved to Voice",
    }),
    msg("m5", new Date(2026, 11, 26, 0, 4, 0)),
    // Sender change splits.
    msg("m6", new Date(2026, 11, 26, 0, 5, 0), {
      senderId: "me",
      senderName: "Me",
    }),
    // Variant change (channel -> friend -> pm) splits.
    msg("m7", new Date(2026, 11, 26, 0, 6, 0), {
      senderId: "me",
      senderName: "Me",
      variant: "friend",
    }),
    msg("m8", new Date(2026, 11, 26, 0, 7, 0), {
      senderId: "me",
      senderName: "Me",
      variant: "pm",
      recipientIdentity: "bob",
    }),
    // Same sender & pm variant, different recipientIdentity -> splits.
    msg("m9", new Date(2026, 11, 26, 0, 8, 0), {
      senderId: "me",
      senderName: "Me",
      variant: "pm",
      recipientIdentity: "carol",
    }),
    // Same sender & pm variant & recipientIdentity within < 15m -> merges.
    msg("m10", new Date(2026, 11, 26, 0, 9, 0), {
      senderId: "me",
      senderName: "Me",
      variant: "pm",
      recipientIdentity: "carol",
    }),
    // Switching from explicit recipientIdentity to undefined -> splits.
    msg("m11", new Date(2026, 11, 26, 0, 10, 0), {
      senderId: "me",
      senderName: "Me",
      variant: "pm",
    }),
    // Incoming inline pm in channel view.
    msg("m12", new Date(2026, 11, 26, 0, 11, 0), {
      senderId: "maya",
      senderName: "Maya",
      variant: "pm",
      recipientIdentity: "me",
    }),
  ];

  const groups = groupChatMessages(boundaryEntries, "me", now);
  assert.deepEqual(
    groups.map((g) => g.items.map((item) => item.entry.id)),
    [
      ["m1", "m2"],
      ["m3"],
      ["m4"],
      ["sys1"],
      ["m5"],
      ["m6"],
      ["m7"],
      ["m8"],
      ["m9", "m10"],
      ["m11"],
      ["m12"],
    ],
  );
  assert.equal(groups[0].timeSeparatorLabel, "Yesterday 23:25");
  assert.equal(groups[1].timeSeparatorLabel, "Yesterday 23:54");
  assert.equal(groups[2].timeSeparatorLabel, "Today 00:02");
  assert.equal(groups[3].timeSeparatorLabel, null);
  assert.equal(groups[4].timeSeparatorLabel, null);
  assert.equal(groups[4].senderId, "maya");

  // Header visibility matrix (channel view vs dedicated DM).
  assert.equal(shouldShowChatSenderHeader(groups[0], false), true); // peer channel
  assert.equal(shouldShowChatSenderHeader(groups[0], true), true); // peer DM
  assert.equal(shouldShowChatSenderHeader(groups[3], false), false); // system pill
  assert.equal(shouldShowChatSenderHeader(groups[5], false), false); // self regular channel
  assert.equal(shouldShowChatSenderHeader(groups[5], true), false); // self regular DM
  assert.equal(shouldShowChatSenderHeader(groups[6], false), false); // self friend variant channel
  assert.equal(shouldShowChatSenderHeader(groups[6], true), false); // self friend variant DM
  assert.equal(shouldShowChatSenderHeader(groups[7], false), true); // self inline pm channel
  assert.equal(shouldShowChatSenderHeader(groups[7], true), false); // self pm in dedicated DM
  assert.equal(shouldShowChatSenderHeader(groups[10], false), true); // peer inline pm channel
});

test("Photo Stack bounds clamping, shrinking arrays, layer transforms, and swipe guards", () => {
  // Shrinking array clamps cleanly without out-of-bounds
  assert.equal(clampStackIndex(4, 2), 1);
  assert.equal(clampStackIndex(-5, 3), 0);
  assert.equal(clampStackIndex(Number.NaN, 3), 0);
  assert.equal(clampStackIndex(2, 0), 0);

  assert.equal(cycleStackIndex(3, 1, 4, true), 0);
  assert.equal(cycleStackIndex(0, -1, 4, true), 3);
  assert.equal(cycleStackIndex(3, 1, 4, false), 3);
  assert.equal(cycleStackIndex(0, -1, 4, false), 0);
  // Current index beyond shrunk array length
  assert.equal(cycleStackIndex(9, 0, 2, true), 1);
  assert.equal(cycleStackIndex(9, 1, 2, true), 0);

  const ids = ["a", "b", "c", "d", "e", "f"];
  const layers = getVisibleStackLayers(ids, 4);
  assert.equal(layers.length, IMESSAGE_PHOTO_STACK_METRICS.maxVisibleLayers);
  assert.deepEqual(
    layers.map((l) => l.id),
    ["e", "f", "a", "b"],
  );
  assert.equal(layers[0].isFront, true);
  assert.equal(layers[1].isFront, false);

  // Shrinking from 6 to 2 while activeIndex was 5
  const shrunk = getVisibleStackLayers(["x", "y"], 5);
  assert.deepEqual(
    shrunk.map((l) => l.id),
    ["y", "x"],
  );
  assert.deepEqual(getVisibleStackLayers([], 0), []);

  // Normal vs Reduced Motion fan transforms
  assert.deepEqual(getPhotoStackLayerTransform(0, false), {
    rotateDeg: 0,
    translateX: 0,
    translateY: 0,
    scale: 1,
  });
  assert.equal(getPhotoStackLayerTransform(1, false).rotateDeg, -4.5);
  assert.equal(getPhotoStackLayerTransform(2, false).rotateDeg, 4.8);
  assert.equal(getPhotoStackLayerTransform(3, false).rotateDeg, -3.2);
  assert.deepEqual(getPhotoStackLayerTransform(2, true), {
    rotateDeg: 0,
    translateX: 8,
    translateY: 6,
    scale: 1,
  });

  // Swipe commit & timestamp collision guard (unified 0.9 Photo Stack ratio)
  assert.equal(IMESSAGE_PHOTO_STACK_METRICS.swipeAxisRatio, 0.9);
  assert.equal(shouldCommitStackSwipe(-60, 10), 1);
  assert.equal(shouldCommitStackSwipe(60, 10), -1);
  assert.equal(shouldCommitStackSwipe(-30, 0), 0);
  assert.equal(shouldCommitStackSwipe(-60, 60), 1);
  assert.equal(shouldCommitStackSwipe(-50, 60), 0);
  assert.equal(shouldEngageStackDrag(10, 10), true);
  assert.equal(shouldEngageStackDrag(8, 12), false);
  assert.equal(shouldEngageStackDrag(4, 0), false);

  assert.equal(shouldTrackTimestampSwipe(-25, 4, false), true);
  assert.equal(shouldTrackTimestampSwipe(-25, 4, true), false);
  assert.equal(shouldTrackTimestampSwipe(25, 4, false), false);
  assert.equal(clampTimestampSwipeOffset(-200), -IMESSAGE_BUBBLE_METRICS.swipeTimestampRevealMaxPx);
  assert.equal(clampTimestampSwipeOffset(20), 0);
});

test("Quick Look Space gating, gallery keys, IME safety, and morph origin geometry", () => {
  // Blocked in text inputs / composer / search / IME / modifiers
  assert.equal(shouldBlockQuickLookSpaceKey({ targetTag: "textarea" }), true);
  assert.equal(shouldBlockQuickLookSpaceKey({ targetTag: "INPUT" }), true);
  assert.equal(shouldBlockQuickLookSpaceKey({ targetTag: "select" }), true);
  assert.equal(shouldBlockQuickLookSpaceKey({ targetIsContentEditable: true }), true);
  assert.equal(shouldBlockQuickLookSpaceKey({ targetRole: "textbox" }), true);
  assert.equal(shouldBlockQuickLookSpaceKey({ targetRole: "searchbox" }), true);
  assert.equal(shouldBlockQuickLookSpaceKey({ targetRole: "combobox" }), true);
  assert.equal(shouldBlockQuickLookSpaceKey({ isComposing: true }), true);
  assert.equal(shouldBlockQuickLookSpaceKey({ keyCode: 229 }), true);
  assert.equal(shouldBlockQuickLookSpaceKey({ hasModifier: true }), true);

  // Allowed on buttons / stack cards / non-editable elements
  assert.equal(shouldBlockQuickLookSpaceKey({ targetTag: "button" }), false);
  assert.equal(shouldBlockQuickLookSpaceKey({ targetTag: "div", targetRole: "group" }), false);

  // Gallery key handling
  assert.equal(shouldHandleGalleryKey({ key: "Escape" }), "close");
  assert.equal(shouldHandleGalleryKey({ key: " ", code: "Space" }), "close");
  assert.equal(shouldHandleGalleryKey({ key: " ", code: "Space", repeat: true }), "none");
  assert.equal(shouldHandleGalleryKey({ key: " ", code: "Space", isComposing: true }), "none");
  assert.equal(shouldHandleGalleryKey({ key: "ArrowLeft", keyCode: 229 }), "none");
  assert.equal(shouldHandleGalleryKey({ key: "ArrowLeft" }), "prev");
  assert.equal(shouldHandleGalleryKey({ key: "ArrowRight" }), "next");
  assert.equal(shouldHandleGalleryKey({ key: "+" }), "zoom_in");
  assert.equal(shouldHandleGalleryKey({ key: "-" }), "zoom_out");
  assert.equal(shouldHandleGalleryKey({ key: "0" }), "zoom_reset");

  // Morph origin math
  const morph = computeQuickLookMorphOrigin(
    { left: 100, top: 200, width: 200, height: 150 },
    { width: 1000, height: 800 },
  );
  assert.ok(morph);
  assert.equal(morph.translateX, -300);
  assert.equal(morph.translateY, -125);
  assert.ok(morph.scale >= 0.18 && morph.scale <= 0.95);
  assert.equal(computeQuickLookMorphOrigin(null, { width: 1000, height: 800 }), null);

  // With the resting rect, the transformed image lands exactly on the thumbnail.
  const source = { left: 40, top: 300, width: 200, height: 100 };
  const target = { left: 250, top: 150, width: 500, height: 250 };
  const exact = computeQuickLookMorphOrigin(source, { width: 1000, height: 800 }, target);
  assert.ok(exact);
  const w = target.width * exact.scale;
  const h = target.height * exact.scale;
  assert.ok(Math.abs(target.left + target.width / 2 + exact.translateX - w / 2 - source.left) < 1e-6);
  assert.ok(Math.abs(target.top + target.height / 2 + exact.translateY - h / 2 - source.top) < 1e-6);
  assert.ok(Math.abs(w - source.width) < 1e-6 && Math.abs(h - source.height) < 1e-6);

  // Small images are drawn at 100% inside the minimum frame, large ones shrink to fit.
  assert.deepEqual(computeQuickLookContentSize(120, 80, { width: 420, height: 280 }), { width: 120, height: 80 });
  assert.deepEqual(computeQuickLookContentSize(2000, 1000, { width: 1000, height: 500 }), { width: 1000, height: 500 });
  assert.deepEqual(computeQuickLookContentSize(0, 0, { width: 640, height: 480 }), { width: 640, height: 480 });
});

test("classifyClipboardPaste deduplicates items/files and preserves mixed text/non-image paste", () => {
  const imgA = { name: "snap.png", size: 1024, type: "image/png", lastModified: 100 };
  const imgADup = { name: "snap.png", size: 1024, type: "image/png", lastModified: 100 };
  const pdf = { name: "doc.pdf", size: 4096, type: "application/pdf", lastModified: 200 };

  // Image duplicated in both items and files -> deduped to 1, preventDefault = true
  const deduped = classifyClipboardPaste({
    items: [{ kind: "file", type: "image/png", getAsFile: () => imgA }],
    files: [imgADup],
    getData: () => "",
  });
  assert.equal(deduped.imageFiles.length, 1);
  assert.equal(deduped.nonImageFiles.length, 0);
  assert.equal(deduped.shouldPreventDefault, true);

  // Plain text paste -> never prevented
  const plainText = classifyClipboardPaste({
    items: [{ kind: "string", type: "text/plain", getAsFile: () => null }],
    files: [],
    getData: () => "hello world",
  });
  assert.equal(plainText.imageFiles.length, 0);
  assert.equal(plainText.hasPlainText, true);
  assert.equal(plainText.shouldPreventDefault, false);

  // Mixed text + non-image file -> text NEVER swallowed
  const mixedNonImage = classifyClipboardPaste({
    items: [
      { kind: "string", type: "text/plain", getAsFile: () => null },
      { kind: "file", type: "application/pdf", getAsFile: () => pdf },
    ],
    files: [pdf],
    getData: () => "check this document",
  });
  assert.equal(mixedNonImage.imageFiles.length, 0);
  assert.equal(mixedNonImage.nonImageFiles.length, 1);
  assert.equal(mixedNonImage.hasPlainText, true);
  assert.equal(mixedNonImage.shouldPreventDefault, false);

  // Image + filename echo in text/plain -> treated as image-only
  const filenameEcho = classifyClipboardPaste({
    items: [
      { kind: "string", type: "text/plain", getAsFile: () => null },
      { kind: "file", type: "image/png", getAsFile: () => imgA },
    ],
    files: [imgADup],
    getData: () => "snap.png",
  });
  assert.equal(filenameEcho.imageFiles.length, 1);
  assert.equal(filenameEcho.shouldPreventDefault, true);

  // Image + real text -> queue image AND preserve text
  const imageWithRealText = classifyClipboardPaste({
    items: [
      { kind: "string", type: "text/plain", getAsFile: () => null },
      { kind: "file", type: "image/png", getAsFile: () => imgA },
    ],
    files: [],
    getData: () => "Look at this awesome view",
  });
  assert.equal(imageWithRealText.imageFiles.length, 1);
  assert.equal(imageWithRealText.hasPlainText, true);
  assert.equal(imageWithRealText.shouldPreventDefault, false);

  // Null clipboard handled safely
  assert.deepEqual(classifyClipboardPaste(null), {
    imageFiles: [],
    nonImageFiles: [],
    hasPlainText: false,
    plainText: "",
    shouldPreventDefault: false,
  });
});

test("blank-area blur guards links, buttons, bubbles, cards, selection, and drags", () => {
  assert.equal(
    shouldBlurOnBlankAreaClick({
      isElement: true,
      matchesInteractiveSelector: false,
      hasActiveTextSelection: false,
      dragDistancePx: 0,
    }),
    true,
  );
  assert.equal(
    shouldBlurOnBlankAreaClick({
      isElement: true,
      matchesInteractiveSelector: true,
      hasActiveTextSelection: false,
      dragDistancePx: 0,
    }),
    false,
  );
  assert.equal(
    shouldBlurOnBlankAreaClick({
      isElement: true,
      matchesInteractiveSelector: false,
      hasActiveTextSelection: true,
      dragDistancePx: 0,
    }),
    false,
  );
  assert.equal(
    shouldBlurOnBlankAreaClick({
      isElement: true,
      matchesInteractiveSelector: false,
      hasActiveTextSelection: false,
      dragDistancePx: 12,
    }),
    false,
  );

  for (const required of [
    "button",
    "a",
    "input",
    "textarea",
    ".chat-bubble",
    ".chat-attachment-card",
    ".chat-photo-stack",
    ".chat-composer",
    ".image-gallery-backdrop",
  ]) {
    assert.ok(
      BLANK_AREA_INTERACTIVE_SELECTOR.includes(required),
      `Expected blank-area guard selector to include ${required}`,
    );
  }
});

test("repository invariants: single RTT dot, #474 3-button titlebar, no Paste button, PTT guard, zero-CDN", () => {
  const channelTreeSrc = readFileSync(join(WEB_ROOT, "src/app/ChannelTreePane.tsx"), "utf8");
  assert.equal(channelTreeSrc.includes("serverRttMs"), false);
  assert.equal(channelTreeSrc.includes("rtt-dot"), false);

  const appSrc = readFileSync(join(WEB_ROOT, "src/app/App.tsx"), "utf8");
  const rttDotMatches = appSrc.match(/class=\{`rtt-dot/g) ?? [];
  assert.equal(rttDotMatches.length, 1, "Connected shell must render exactly one .rtt-dot");
  assert.ok(appSrc.includes("isQuickLookBlockingSpace"), "PTT Space handler must yield to Quick Look");
  assert.ok(appSrc.includes("toolbar-pill-group"), "#474 minimal 3-button pill group must remain");
  assert.ok(appSrc.includes("toolbar-more-menu"), "#474 single More menu must remain");

  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  assert.equal(/Paste image/i.test(chatSrc), false, "Must NOT render a standalone Paste image button");
  assert.equal(chatSrc.includes('class="chat-header"'), false, "v2 must remove <header class=\"chat-header\"> above chat");
  assert.ok(chatSrc.includes("chat-plus-btn"), "v2 must render left + composer menu button");
  assert.ok(chatSrc.includes("Send Image") && chatSrc.includes("Send File"), "v2 + menu must offer distinct Send Image and Send File");
  assert.ok(chatSrc.includes("send-btn embedded"), "v2 must embed conditional send button inside composer field");
  assert.ok(chatSrc.includes('closest(".chat-photo-stack")'), "handleScrollPointerDown must ignore Photo Stack origin");

  const cssSrc = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  assert.ok(cssSrc.includes("opacity: 0.45 !important"), "Reduced-motion typing dots must use 0.45 opacity");
  assert.ok(cssSrc.includes(".chat-typing-reduced-label"), "Reduced-motion typing caption must exist");
  assert.equal(/https?:\/\/fonts\.googleapis|cdn\.jsdelivr|unpkg\.com|cdnjs\.cloudflare/i.test(cssSrc), false);

  const indexHtml = readFileSync(join(WEB_ROOT, "index.html"), "utf8");
  assert.equal(/https?:\/\//i.test(indexHtml), false, "index.html must stay strictly zero-CDN");
});

test("iMessage v2 helpers: Photo Stack lock, inline send visibility, unread 99+ cap, and Send File validation", () => {
  assert.equal(shouldTrackTimestampSwipe(-40, 2, false, false), true);
  assert.equal(shouldTrackTimestampSwipe(-40, 2, true, false), false);
  assert.equal(shouldTrackTimestampSwipe(-40, 2, false, true), false);

  assert.equal(shouldShowInlineSendButton("", 0), false);
  assert.equal(shouldShowInlineSendButton("   \n\t ", 0), false);
  assert.equal(shouldShowInlineSendButton("hi", 0), true);
  assert.equal(shouldShowInlineSendButton("", 1), true);

  assert.equal(formatUnreadBadgeCount(null), null);
  assert.equal(formatUnreadBadgeCount(0), null);
  assert.equal(formatUnreadBadgeCount(-5), null);
  assert.equal(formatUnreadBadgeCount(3), "3");
  assert.equal(formatUnreadBadgeCount(99), "99");
  assert.equal(formatUnreadBadgeCount(100), "99+");
  assert.equal(formatUnreadBadgeCount(450), "99+");

  const badOnly = validateSendFileSelection([{ name: "notes.pdf", type: "application/pdf", size: 1200 }]);
  assert.equal(badOnly.supportedImages.length, 0);
  assert.equal(badOnly.unsupportedFiles.length, 1);
  assert.match(badOnly.errorMessage ?? "", /application\/pdf/);

  const mixed = validateSendFileSelection([
    { name: "photo.png", type: "image/png", size: 512 },
    { name: "archive.zip", type: "application/zip", size: 2048 },
  ]);
  assert.equal(mixed.supportedImages.length, 1);
  assert.equal(mixed.unsupportedFiles.length, 1);
  assert.match(mixed.errorMessage ?? "", /application\/zip/);

  const imagesOnly = validateSendFileSelection([
    { name: "a.webp", type: "image/webp", size: 100 },
  ]);
  assert.equal(imagesOnly.supportedImages.length, 1);
  assert.equal(imagesOnly.errorMessage, null);
});

test("Issue #556 eager .original UI invariants: non-nested Retry pill, badge tokens, WCAG AA contrast, reduced motion, zero-CDN/dangerouslySetInnerHTML", () => {
  const photoStackSrc = readFileSync(join(WEB_ROOT, "src/app/PhotoStackView.tsx"), "utf8");
  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  const cssSrc = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");

  // Non-nested Retry button: OriginalDownloadBadge MUST be rendered as a sibling after the open button.
  assert.ok(photoStackSrc.includes("OriginalDownloadBadge"));
  const singleOpenBtnEnd = photoStackSrc.indexOf("</button>", photoStackSrc.indexOf("chat-attachment-open-btn"));
  const badgeCallIdx = photoStackSrc.indexOf("<OriginalDownloadBadge", photoStackSrc.indexOf("chat-attachment-open-btn"));
  assert.ok(singleOpenBtnEnd > 0 && badgeCallIdx > singleOpenBtnEnd, "Retry pill MUST NOT be nested inside outer <button>");

  // Idle must NOT render perpetual spinner badge; only downloading/failed render OriginalDownloadBadge.
  assert.ok(photoStackSrc.includes('state.status === "downloading"'));
  assert.ok(photoStackSrc.includes('state.status === "failed"'));
  assert.ok(photoStackSrc.includes("evaluateQuickLookOpenGate"));
  assert.ok(photoStackSrc.includes("formatOriginalDownloadAriaLabel"));
  assert.ok(chatSrc.includes("evaluateQuickLookOpenGate"));
  assert.ok(chatSrc.includes("onRetryOriginal"));
  assert.ok(chatSrc.includes("onEnqueueOriginal"));

  // CSS positioning, frosted downloading/failed pill tokens, and prefers-reduced-motion.
  const cardRule = cssSrc.match(/\.chat-attachment-card\s*\{[^}]*\}/)?.[0] ?? "";
  assert.ok(cardRule.includes("position: relative"), ".chat-attachment-card must set position: relative for bottom-trailing pills");
  assert.ok(cssSrc.includes(".chat-original-badge.downloading"));
  assert.ok(cssSrc.includes("rgba(0, 0, 0, 0.46)"));
  assert.ok(cssSrc.includes(".chat-original-badge.failed"));
  assert.ok(cssSrc.includes("rgba(185, 28, 28, 0.88)"));
  assert.ok(cssSrc.includes(".chat-original-spinner"));
  assert.ok(cssSrc.includes("animation: none !important"));
  assert.equal(/dangerouslySetInnerHTML/.test(photoStackSrc), false);
  assert.equal(/dangerouslySetInnerHTML/.test(chatSrc), false);

  // Verify WCAG AA >= 4.5:1 contrast for white text on red-tinted Retry pill over pure white (#fff) & pure black (#000).
  const relLum = (r: number, g: number, b: number) => {
    const ch = (v: number) => {
      const s = v / 255;
      return s <= 0.03928 ? s / 12.92 : ((s + 0.055) / 1.055) ** 2.4;
    };
    return 0.2126 * ch(r) + 0.7152 * ch(g) + 0.0722 * ch(b);
  };
  const alpha = 0.88;
  const overWhite = relLum(185 * alpha + 255 * (1 - alpha), 28 * alpha + 255 * (1 - alpha), 28 * alpha + 255 * (1 - alpha));
  const overBlack = relLum(185 * alpha, 28 * alpha, 28 * alpha);
  const whiteContrastLight = 1.05 / (overWhite + 0.05);
  const whiteContrastDark = 1.05 / (overBlack + 0.05);
  assert.ok(whiteContrastLight >= 4.5, `Expected >= 4.5:1 over light bg, got ${whiteContrastLight.toFixed(2)}`);
  assert.ok(whiteContrastDark >= 4.5, `Expected >= 4.5:1 over dark bg, got ${whiteContrastDark.toFixed(2)}`);
});

test("Issue #617: scroll-edge opacity math, Photo Stack wheel flip/lock, corner tail sampler, context menu, and Quick Look bounds", () => {
  // 1. Soft scroll-edge opacity strictly 0 at exact top/bottom and empty states.
  assert.deepEqual(
    computeScrollEdgeOpacities({ scrollTop: 50, scrollHeight: 500, clientHeight: 200, hasContent: false }),
    { topEdgeOpacity: 0, bottomEdgeOpacity: 0, hasOverflow: false },
  );
  assert.deepEqual(
    computeScrollEdgeOpacities({ scrollTop: 0, scrollHeight: 200, clientHeight: 200, hasContent: true }),
    { topEdgeOpacity: 0, bottomEdgeOpacity: 0, hasOverflow: false },
  );
  const atTop = computeScrollEdgeOpacities({ scrollTop: 2, scrollHeight: 500, clientHeight: 200 });
  assert.equal(atTop.topEdgeOpacity, 0);
  assert.equal(atTop.bottomEdgeOpacity, 1);
  assert.equal(atTop.hasOverflow, true);
  const atBottom = computeScrollEdgeOpacities({ scrollTop: 298, scrollHeight: 500, clientHeight: 200 });
  assert.equal(atBottom.topEdgeOpacity, 1);
  assert.equal(atBottom.bottomEdgeOpacity, 0);
  const mid = computeScrollEdgeOpacities({ scrollTop: 20, scrollHeight: 500, clientHeight: 200 });
  assert.equal(mid.topEdgeOpacity, 0.5);
  assert.equal(mid.bottomEdgeOpacity, 1);

  // 2. Wheel-flip accumulation, cooldown, direction reversal, and idle reset.
  let ws = INITIAL_WHEEL_FLIP_STATE;
  const vert = reducePhotoStackWheelFlip(ws, { deltaX: 5, deltaY: 20, nowMs: 100 });
  assert.equal(vert.consumed, false);
  assert.equal(vert.step, 0);

  const first = reducePhotoStackWheelFlip(ws, { deltaX: 24, deltaY: 2, nowMs: 100 });
  assert.equal(first.consumed, true);
  assert.equal(first.step, 0);
  ws = first.state;

  const second = reducePhotoStackWheelFlip(ws, { deltaX: 24, deltaY: 1, nowMs: 140 });
  assert.equal(second.step, 1);
  ws = second.state;

  // Cooldown blocks rapid duplicate flips.
  const cooled = reducePhotoStackWheelFlip(ws, { deltaX: 80, deltaY: 0, nowMs: 250 });
  assert.equal(cooled.consumed, true);
  assert.equal(cooled.step, 0);

  // After cooldown, negative flick flips backwards by 1.
  const back = reducePhotoStackWheelFlip(ws, { deltaX: -50, deltaY: 0, nowMs: 500 });
  assert.equal(back.step, -1);

  // 3. Drag-end interaction lock preserves lock when pointer stays hovered.
  assert.equal(nextStackInteractionLockAfterDragEnd(true), true);
  assert.equal(nextStackInteractionLockAfterDragEnd(false), false);

  // 4. Start-point-latched swipe arbitration deconflicted from text selection & Photo Stack.
  assert.equal(
    shouldAllowTimelineSwipeStart({
      isStackDragging: false,
      isStackInteractionLocked: false,
      startedInPhotoStack: false,
      hasActiveTextSelection: false,
    }),
    true,
  );
  assert.equal(
    shouldAllowTimelineSwipeStart({
      isStackDragging: false,
      isStackInteractionLocked: false,
      startedInPhotoStack: true,
      hasActiveTextSelection: false,
    }),
    false,
  );
  assert.equal(
    shouldAllowTimelineSwipeStart({
      isStackDragging: false,
      isStackInteractionLocked: false,
      startedInPhotoStack: false,
      hasActiveTextSelection: true,
    }),
    false,
  );

  // 5. Corner color patch sampling (2x2 image: top red, bottom blue).
  const rgba2x2 = new Uint8ClampedArray([
    200, 10, 20, 255, 200, 10, 20, 255,
    10, 40, 220, 255, 10, 40, 220, 255,
  ]);
  assert.deepEqual(sampleCornerPatchGradient(rgba2x2, 2, 2), {
    topColor: "rgb(200, 10, 20)",
    bottomColor: "rgb(10, 40, 220)",
  });
  const transparent = new Uint8ClampedArray(16);
  assert.equal(sampleCornerPatchGradient(transparent, 2, 2), null);

  // 6. Viewport-clamped context menu positioning.
  assert.deepEqual(clampContextMenuPosition(990, 750, 180, 110, 1000, 800, 8), {
    left: 812,
    top: 682,
  });
  assert.deepEqual(clampContextMenuPosition(-20, 2, 180, 110, 1000, 800, 8), {
    left: 8,
    top: 8,
  });

  // 7. Quick Look frame bounds [360x280, 78vw x 78vh] and 0.78 morph origin factor.
  assert.equal(QUICK_LOOK_METRICS.minWidthPx, 360);
  assert.equal(QUICK_LOOK_METRICS.minHeightPx, 280);
  assert.equal(QUICK_LOOK_METRICS.maxViewportFraction, 0.78);
  assert.deepEqual(computeQuickLookFrameSize(2000, 1000, 1280, 800), { width: 998, height: 499 });
  assert.deepEqual(computeQuickLookFrameSize(500, 400, 1280, 800), { width: 500, height: 400 });
  assert.deepEqual(computeQuickLookFrameSize(120, 80, 1280, 800), { width: 420, height: 280 });
  assert.deepEqual(computeQuickLookFrameSize(0, 0, 1280, 800), { width: 640, height: 480 });
  const morph78 = computeQuickLookMorphOrigin(
    { left: 100, top: 200, width: 200, height: 150 },
    { width: 1000, height: 800 },
  );
  assert.ok(morph78);
  assert.equal(morph78.scale, 0.24);

  // 8. Hover timestamp dwell & max bubble width constants.
  assert.equal(CHAT_HOVER_TIMESTAMP_DELAY_MS, 80);
  assert.equal(CHAT_HOVER_BUBBLE_MAX_WIDTH_RATIO, 0.9);
});

test("Issue #617 static parity invariants: scroll-edge overlays, photo stack menu/tail, Quick Look fallback, hover dwell", () => {
  const photoStackSrc = readFileSync(join(WEB_ROOT, "src/app/PhotoStackView.tsx"), "utf8");
  const gallerySrc = readFileSync(join(WEB_ROOT, "src/app/ImageGalleryModal.tsx"), "utf8");
  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  const channelTreeSrc = readFileSync(join(WEB_ROOT, "src/app/ChannelTreePane.tsx"), "utf8");
  const cssSrc = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");

  assert.ok(photoStackSrc.includes("onWheel={handleWheel}"));
  assert.ok(photoStackSrc.includes("nextStackInteractionLockAfterDragEnd(isPointerHoveredRef.current)"));
  assert.ok(photoStackSrc.includes("SinglePhotoTail"));
  assert.ok(photoStackSrc.includes("Copy Image"));
  assert.ok(photoStackSrc.includes("Open in Quick Look"));
  assert.ok(photoStackSrc.includes("Show as Grid"));
  assert.ok(photoStackSrc.includes("Show as Stack"));

  assert.ok(gallerySrc.includes("computeQuickLookFrameSize"));
  assert.ok(gallerySrc.includes('getCachedAttachmentUrl(currentId, "thumb")'));

  assert.ok(chatSrc.includes("activeDragSwipeAllowedRef"));
  assert.ok(chatSrc.includes("useLayoutEffect"));
  assert.ok(chatSrc.includes("resolveScrollToBottomState"));
  assert.ok(chatSrc.includes("chat-sender-btn"));
  assert.ok(chatSrc.includes("ScrollEdgeOverlays"));
  assert.ok(channelTreeSrc.includes("pull_dismiss"));
  assert.ok(channelTreeSrc.includes("ScrollEdgeOverlays"));

  for (const hostClass of [
    ".chat-scroll-host",
    ".channel-list-scroll-host",
    ".welcome-sidebar-host",
    ".move-picker-scroll-host",
    ".prefs-body-host",
    ".mixer-sidebar-scroll-host",
    ".mixer-detail-scroll-host",
    ".golive-body-host",
  ]) {
    assert.ok(cssSrc.includes(hostClass), `Missing scroll-edge host CSS for ${hostClass}`);
  }
  assert.ok(cssSrc.includes("backdrop-filter: blur(10px)"));
  assert.ok(cssSrc.includes("prefers-reduced-transparency: reduce"));
  assert.ok(cssSrc.includes("transition-delay: 80ms"));
  assert.ok(cssSrc.includes("max-width: 90%"));
  assert.ok(cssSrc.includes("scrollbar-width: none"));
});

test("Issue #631 TypingComposerEmitter, formatTypingSummary, sliceTypingAvatarStack, and UI parity", () => {
  assert.deepEqual(TYPING_UI_TOKENS, {
    miniAvatarSizePx: 18,
    miniAvatarOverlapPx: -4,
    miniAvatarRingWidthPx: 1.5,
    maxVisibleMiniAvatars: 3,
    heartbeatIntervalMs: 3000,
    idleTimeoutMs: 4000,
    defaultTtlMs: 6000,
    minTtlMs: 2000,
    maxTtlMs: 10000,
  });

  // Localized summary captions (ZH & EN for 1, 2, 4+ typers).
  assert.equal(formatTypingSummary([], "en"), "");
  assert.equal(formatTypingSummary(["Alice"], "zh-Hans"), "Alice 正在输入…");
  assert.equal(formatTypingSummary(["Alice", "Bob"], "zh-Hans"), "Alice、Bob 正在输入…");
  assert.equal(
    formatTypingSummary(["Alice", "Bob", "Carol", "Dave"], "zh-Hans"),
    "Alice、Bob 等 4 人正在输入…",
  );
  assert.equal(formatTypingSummary(["Alice"], "en"), "Alice is typing…");
  assert.equal(formatTypingSummary(["Alice", "Bob"], "en"), "Alice and Bob are typing…");
  assert.equal(
    formatTypingSummary(["Alice", "Bob", "Carol", "Dave"], "en"),
    "Alice, Bob, and 2 more are typing…",
  );

  // Avatar slicing bounds visible avatars to max 3.
  const sliced = sliceTypingAvatarStack(["a", "b", "c", "d", "e"]);
  assert.deepEqual(sliced.visible, ["a", "b", "c"]);
  assert.equal(sliced.overflowCount, 2);

  // Fake clock & timer scheduler for TypingComposerEmitter.
  let now = 1000;
  let nextHandle = 1;
  const timers = new Map<number, { at: number; fn: () => void }>();
  const emitted: Array<{ target: TypingTarget; isTyping: boolean; at: number }> = [];

  const advanceTo = (targetMs: number) => {
    while (true) {
      let earliestId: number | null = null;
      let earliestAt = Infinity;
      for (const [id, t] of timers.entries()) {
        if (t.at <= targetMs && t.at < earliestAt) {
          earliestAt = t.at;
          earliestId = id;
        }
      }
      if (earliestId === null) break;
      const item = timers.get(earliestId)!;
      timers.delete(earliestId);
      now = item.at;
      item.fn();
    }
    now = targetMs;
  };

  const emitter = new TypingComposerEmitter({
    nowMs: () => now,
    setTimeoutFn: (fn, delayMs) => {
      const id = nextHandle++;
      timers.set(id, { at: now + delayMs, fn });
      return id;
    },
    clearTimeoutFn: (handle) => {
      timers.delete(handle as number);
    },
    onEmit: (target, isTyping) => {
      emitted.push({ target: { ...target }, isTyping, at: now });
    },
  });

  // Immediate true on first non-empty edit.
  emitter.notifyChanged("h", { scope: "channel", id: "lobby" });
  assert.deepEqual(emitted, [{ target: { scope: "channel", id: "lobby" }, isTyping: true, at: 1000 }]);

  // Subsequent edit within 3s resets idle without spamming start.
  advanceTo(2500);
  emitter.notifyChanged("he", { scope: "channel", id: "lobby" });
  assert.equal(emitted.length, 1);

  // 3.0s heartbeat fires at t=4000.
  advanceTo(4000);
  assert.equal(emitted.length, 2);
  assert.equal(emitted[1].isTyping, true);
  assert.equal(emitted[1].at, 4000);

  // 4.0s idle after t=2500 edit fires stop at t=6500.
  advanceTo(6500);
  assert.equal(emitted.length, 3);
  assert.deepEqual(emitted[2], { target: { scope: "channel", id: "lobby" }, isTyping: false, at: 6500 });

  // Duplicate stop calls are suppressed.
  emitter.stop("blur");
  emitter.stop("send");
  assert.equal(emitted.length, 3);

  // Switching targets stops previous target immediately and starts new target.
  emitter.notifyChanged("hi", { scope: "channel", id: "lobby" });
  emitter.notifyChanged("yo", { scope: "direct", id: "bob" });
  assert.deepEqual(emitted.slice(3), [
    { target: { scope: "channel", id: "lobby" }, isTyping: true, at: 6500 },
    { target: { scope: "channel", id: "lobby" }, isTyping: false, at: 6500 },
    { target: { scope: "direct", id: "bob" }, isTyping: true, at: 6500 },
  ]);

  // Clearing to empty stops immediately.
  emitter.notifyChanged("   ", { scope: "direct", id: "bob" });
  assert.deepEqual(emitted[6], { target: { scope: "direct", id: "bob" }, isTyping: false, at: 6500 });

  // Send / blur stops immediately.
  emitter.notifyChanged("ping", { scope: "direct", id: "bob" });
  emitter.stop("send");
  assert.equal(emitted[7].isTyping, true);
  assert.equal(emitted[8].isTyping, false);

  emitter.notifyChanged("draft", { scope: "direct", id: "bob" });
  emitter.stop("blur");
  assert.equal(emitted[9].isTyping, true);
  assert.equal(emitted[10].isTyping, false);
  emitter.dispose();
  assert.equal(timers.size, 0);

  // Static UI invariants.
  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  assert.ok(chatSrc.includes("chat-typing-avatar-stack"));
  assert.ok(chatSrc.includes("chat-typing-caption"));
  assert.ok(chatSrc.includes("formatTypingSummary"));
  assert.ok(chatSrc.includes("onComposerTypingActivity"));
  assert.ok(chatSrc.includes("onComposerTypingStop"));
  assert.ok(chatSrc.includes('onBlur={() => {'));
});

test("Issue #706 static parity: image above text, attachments inside the capsule, centered jump button", () => {
  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  const cssSrc = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  const welcomeSrc = readFileSync(join(WEB_ROOT, "src/app/WelcomeView.tsx"), "utf8");

  assert.ok(chatSrc.indexOf("<PhotoStackView") < chatSrc.indexOf('<div class="chat-item-row">'));
  const field = chatSrc.indexOf("class={`chat-composer-field");
  const strip = chatSrc.indexOf('class="chat-pending-strip"');
  const divider = chatSrc.indexOf('class="chat-composer-divider"');
  const row = chatSrc.indexOf('class="chat-composer-input-row"');
  assert.ok(field > 0 && field < strip && strip < divider && divider < row);
  assert.equal(chatSrc.includes("Shift+Return"), false);

  const jumpRule = cssSrc.match(/\.chat-scroll-to-bottom\s*\{[^}]*\}/)?.[0] ?? "";
  assert.ok(jumpRule.includes("left: 50%") && jumpRule.includes("translateX(-50%)"));
  const stripRule = cssSrc.match(/\.chat-pending-strip\s*\{[^}]*\}/)?.[0] ?? "";
  assert.equal(stripRule.includes("backdrop-filter"), false, "strip must not nest a second glass surface");
  assert.ok(/\.participant-row\.self \.participant-name\s*\{\s*color: var\(--self-accent\)/.test(cssSrc));
  assert.equal(/logo-(purple|dark)-glass/.test(welcomeSrc), false);
});
