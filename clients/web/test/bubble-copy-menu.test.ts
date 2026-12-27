import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { fileURLToPath } from "node:url";
import { test } from "node:test";

import {
  extractBubbleSelectedText,
  getMessageCopyLabels,
  resolveEffectiveBubbleSelectedText,
  resolveMessageCopyAction,
} from "../src/app/imessage.ts";
import type {
  BubbleNodeLike,
  BubbleRangeLike,
  BubbleSelectionLike,
} from "../src/app/imessage.ts";

const WEB_ROOT = join(dirname(fileURLToPath(import.meta.url)), "..");

function makeBubble(children: readonly unknown[]): BubbleNodeLike {
  const contained = new Set<unknown>(children);
  const self: BubbleNodeLike = {
    contains(node: unknown): boolean {
      return node === self || contained.has(node);
    },
  };
  return self;
}

test("getMessageCopyLabels returns localized English and Chinese labels", () => {
  assert.deepEqual(getMessageCopyLabels(), {
    copyMenuItem: "Copy",
    copySelectedMenuItem: "Copy Selected Text",
  });
  assert.deepEqual(getMessageCopyLabels("en-US"), {
    copyMenuItem: "Copy",
    copySelectedMenuItem: "Copy Selected Text",
  });
  assert.deepEqual(getMessageCopyLabels("zh"), {
    copyMenuItem: "复制",
    copySelectedMenuItem: "复制所选文本",
  });
  assert.deepEqual(getMessageCopyLabels("zh-Hans"), {
    copyMenuItem: "复制",
    copySelectedMenuItem: "复制所选文本",
  });
  assert.deepEqual(getMessageCopyLabels("zh_CN"), {
    copyMenuItem: "复制",
    copySelectedMenuItem: "复制所选文本",
  });
});

test("resolveMessageCopyAction handles full raw body, selected text, deleted, and empty messages", () => {
  // Empty selection -> full raw body preserving leading/trailing whitespace & emoji sequences
  assert.deepEqual(
    resolveMessageCopyAction({
      body: "  hello 😀🔥  ",
      selectedText: "",
      locale: "en",
    }),
    {
      kind: "copy_message",
      label: "Copy",
      text: "  hello 😀🔥  ",
    },
  );
  assert.deepEqual(
    resolveMessageCopyAction({
      body: "  😀  🔥  ",
      selectedText: null,
      locale: "zh-Hans",
    }),
    {
      kind: "copy_message",
      label: "复制",
      text: "  😀  🔥  ",
    },
  );

  // Non-empty selection -> selected substring verbatim
  assert.deepEqual(
    resolveMessageCopyAction({
      body: "hello world",
      selectedText: "world",
      locale: "en",
    }),
    {
      kind: "copy_selected_text",
      label: "Copy Selected Text",
      text: "world",
    },
  );
  assert.deepEqual(
    resolveMessageCopyAction({
      body: "你好，世界",
      selectedText: "世界",
      locale: "zh-CN",
    }),
    {
      kind: "copy_selected_text",
      label: "复制所选文本",
      text: "世界",
    },
  );

  // Deleted message -> none (never exposes deleted body or stale selection)
  assert.deepEqual(
    resolveMessageCopyAction({
      body: "secret deleted text",
      deletedAt: "2026-12-27T08:00:00Z",
      selectedText: "secret",
      locale: "en",
    }),
    { kind: "none", label: "", text: "" },
  );

  // Empty body -> none (even if selectedText were somehow non-empty)
  assert.deepEqual(
    resolveMessageCopyAction({
      body: "",
      selectedText: "stale",
      locale: "en",
    }),
    { kind: "none", label: "", text: "" },
  );
});

test("extractBubbleSelectedText rejects null, collapsed, empty, out-of-bubble, cross-bubble, and non-intersecting selections", () => {
  const insideA1 = { id: "a1" };
  const insideA2 = { id: "a2" };
  const insideB1 = { id: "b1" };
  const outside = { id: "outside" };
  const bubbleA = makeBubble([insideA1, insideA2]);
  const bubbleB = makeBubble([insideB1]);

  // Null / undefined selection or bubble
  assert.equal(extractBubbleSelectedText(null, bubbleA), "");
  assert.equal(extractBubbleSelectedText(undefined, bubbleA), "");
  assert.equal(
    extractBubbleSelectedText(
      { isCollapsed: false, anchorNode: insideA1, focusNode: insideA1, toString: () => "hi" },
      null,
    ),
    "",
  );

  // Collapsed or empty text
  assert.equal(
    extractBubbleSelectedText(
      { isCollapsed: true, anchorNode: insideA1, focusNode: insideA1, toString: () => "hi" },
      bubbleA,
    ),
    "",
  );
  assert.equal(
    extractBubbleSelectedText(
      { isCollapsed: false, anchorNode: insideA1, focusNode: insideA1, toString: () => "" },
      bubbleA,
    ),
    "",
  );

  // Valid selection inside clicked bubble (with and without Range API)
  const validNoRange: BubbleSelectionLike = {
    isCollapsed: false,
    anchorNode: insideA1,
    focusNode: insideA2,
    toString: () => " selected text ",
  };
  assert.equal(extractBubbleSelectedText(validNoRange, bubbleA), " selected text ");

  const validWithRange: BubbleSelectionLike = {
    isCollapsed: false,
    anchorNode: insideA1,
    focusNode: insideA2,
    rangeCount: 1,
    getRangeAt: (): BubbleRangeLike => ({
      startContainer: insideA1,
      endContainer: insideA2,
      intersectsNode: (node) => node === bubbleA,
    }),
    toString: () => "alpha beta",
  };
  assert.equal(extractBubbleSelectedText(validWithRange, bubbleA), "alpha beta");

  // Selection directly on bubble element itself
  assert.equal(
    extractBubbleSelectedText(
      { isCollapsed: false, anchorNode: bubbleA, focusNode: bubbleA, toString: () => "🔥" },
      bubbleA,
    ),
    "🔥",
  );

  // Selection completely inside another bubble
  assert.equal(
    extractBubbleSelectedText(
      {
        isCollapsed: false,
        anchorNode: insideB1,
        focusNode: insideB1,
        rangeCount: 1,
        getRangeAt: () => ({
          startContainer: insideB1,
          endContainer: insideB1,
          intersectsNode: (node) => node === bubbleB,
        }),
        toString: () => "other bubble",
      },
      bubbleA,
    ),
    "",
  );

  // Selection outside the timeline
  assert.equal(
    extractBubbleSelectedText(
      { isCollapsed: false, anchorNode: outside, focusNode: outside, toString: () => "header" },
      bubbleA,
    ),
    "",
  );

  // Cross-bubble selection (forward and backward)
  assert.equal(
    extractBubbleSelectedText(
      {
        isCollapsed: false,
        anchorNode: insideA1,
        focusNode: insideB1,
        rangeCount: 1,
        getRangeAt: () => ({
          startContainer: insideA1,
          endContainer: insideB1,
          intersectsNode: () => true,
        }),
        toString: () => "cross forward",
      },
      bubbleA,
    ),
    "",
  );
  assert.equal(
    extractBubbleSelectedText(
      {
        isCollapsed: false,
        anchorNode: insideB1,
        focusNode: insideA1,
        rangeCount: 1,
        getRangeAt: () => ({
          startContainer: insideA1,
          endContainer: insideB1,
          intersectsNode: () => true,
        }),
        toString: () => "cross backward",
      },
      bubbleA,
    ),
    "",
  );

  // Range API rejects non-intersecting range even if anchor/focus claim inside
  assert.equal(
    extractBubbleSelectedText(
      {
        isCollapsed: false,
        anchorNode: insideA1,
        focusNode: insideA2,
        rangeCount: 1,
        getRangeAt: () => ({
          startContainer: insideA1,
          endContainer: insideA2,
          intersectsNode: () => false,
        }),
        toString: () => "spoofed",
      },
      bubbleA,
    ),
    "",
  );

  // Range API rejects endpoint outside bubble even if anchor/focus claim inside
  assert.equal(
    extractBubbleSelectedText(
      {
        isCollapsed: false,
        anchorNode: insideA1,
        focusNode: insideA2,
        rangeCount: 1,
        getRangeAt: () => ({
          startContainer: insideA1,
          endContainer: insideB1,
          intersectsNode: () => true,
        }),
        toString: () => "range leak",
      },
      bubbleA,
    ),
    "",
  );

  // Missing range (rangeCount === 0) or missing anchor/focus without verified range
  assert.equal(
    extractBubbleSelectedText(
      {
        isCollapsed: false,
        anchorNode: insideA1,
        focusNode: insideA2,
        rangeCount: 0,
        toString: () => "no range",
      },
      bubbleA,
    ),
    "",
  );
  assert.equal(
    extractBubbleSelectedText(
      { isCollapsed: false, anchorNode: null, focusNode: null, toString: () => "unscoped" },
      bubbleA,
    ),
    "",
  );
  assert.equal(
    extractBubbleSelectedText(
      {
        isCollapsed: false,
        anchorNode: null,
        focusNode: null,
        rangeCount: 1,
        getRangeAt: () => ({
          startContainer: insideA1,
          endContainer: insideA2,
          intersectsNode: (node) => node === bubbleA,
        }),
        toString: () => "range scoped",
      },
      bubbleA,
    ),
    "range scoped",
  );
  assert.equal(
    extractBubbleSelectedText(
      {
        isCollapsed: false,
        anchorNode: insideA1,
        focusNode: insideA2,
        rangeCount: 2,
        getRangeAt: (idx) =>
          idx === 0
            ? { startContainer: insideA1, endContainer: insideA2, intersectsNode: () => true }
            : { startContainer: insideB1, endContainer: insideB1, intersectsNode: () => false },
        toString: () => "multi-range cross",
      },
      bubbleA,
    ),
    "",
  );
  assert.equal(
    extractBubbleSelectedText(
      {
        isCollapsed: false,
        anchorNode: insideA1,
        focusNode: insideA2,
        rangeCount: 1,
        getRangeAt: () => {
          throw new Error("IndexSizeError");
        },
        toString: () => "throwing range",
      },
      bubbleA,
    ),
    "",
  );
});

test("resolveEffectiveBubbleSelectedText prefers live in-bubble selection and blocks foreign leaks", () => {
  const insideA = { id: "a" };
  const insideB = { id: "b" };
  const bubbleA = makeBubble([insideA]);

  // Live selection updated inside the same bubble overrides stale snapshot
  assert.equal(
    resolveEffectiveBubbleSelectedText(
      { isCollapsed: false, anchorNode: insideA, focusNode: insideA, toString: () => "fresh" },
      bubbleA,
      "stale",
    ),
    "fresh",
  );

  // Collapsed selection at click time falls back to open-time snapshot
  assert.equal(
    resolveEffectiveBubbleSelectedText(
      { isCollapsed: true, anchorNode: insideA, focusNode: insideA, toString: () => "" },
      bubbleA,
      "snapshot",
    ),
    "snapshot",
  );

  // Non-collapsed selection moved to another bubble never leaks foreign text or stale snapshot
  assert.equal(
    resolveEffectiveBubbleSelectedText(
      { isCollapsed: false, anchorNode: insideB, focusNode: insideB, toString: () => "foreign" },
      bubbleA,
      "stale",
    ),
    "",
  );

  // Empty rangeCount (0) is treated as collapsed, keeping open-time snapshot
  assert.equal(
    resolveEffectiveBubbleSelectedText(
      { isCollapsed: false, anchorNode: null, focusNode: null, rangeCount: 0, toString: () => "" },
      bubbleA,
      "snapshot",
    ),
    "snapshot",
  );

  // Detached bubble (null) with foreign non-collapsed selection returns ""
  assert.equal(
    resolveEffectiveBubbleSelectedText(
      { isCollapsed: false, anchorNode: insideB, focusNode: insideB, toString: () => "foreign" },
      null,
      "stale",
    ),
    "",
  );
});

test("ChatPane.tsx unifies dynamic Copy / Copy Selected Text with Edit and Read by… without selection theft", () => {
  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  assert.ok(chatSrc.includes("extractBubbleSelectedText("));
  assert.ok(chatSrc.includes("resolveEffectiveBubbleSelectedText("));
  assert.ok(chatSrc.includes("resolveMessageCopyAction("));
  assert.ok(chatSrc.includes("clampContextMenuPosition("));
  assert.ok(chatSrc.includes("msgContextMenuBubbleRef"));
  assert.ok(chatSrc.includes("onMouseDown={(e) => e.preventDefault()}"));
  assert.ok(chatSrc.includes("navigator.clipboard?.writeText"));
  assert.ok(chatSrc.includes('document.execCommand("copy")'));
  assert.ok(chatSrc.includes("copyAction && copyAction.kind !== \"none\" && ctxEntry"));
  assert.ok(chatSrc.includes("e.clipboardData.setData(\"text/plain\", entry.body)"));

  // Must not auto-select or wipe DOM selection inside handleBubbleContextMenu
  const handlerStart = chatSrc.indexOf("const handleBubbleContextMenu =");
  assert.ok(handlerStart >= 0);
  const handlerSlice = chatSrc.slice(handlerStart, handlerStart + 1400);
  assert.equal(handlerSlice.includes("removeAllRanges"), false);
  assert.equal(handlerSlice.includes("selectAllChildren"), false);
  assert.equal(handlerSlice.includes("addRange"), false);
});
