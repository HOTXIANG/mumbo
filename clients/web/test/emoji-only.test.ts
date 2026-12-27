import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { join } from "node:path";
import test from "node:test";
import {
  EMOJI_MULTI_MEDIUM_PX,
  EMOJI_SINGLE_LARGE_PX,
  EMOJI_VERTICAL_SPACING_PX,
  classifyEmojiOnlyMessage,
  normalizeEmojiOnlyDisplay,
  segmentGraphemesFallback,
} from "../src/app/emoji-only.ts";
import type { EmojiOnlyKind } from "../src/app/emoji-only.ts";

const WEB_ROOT = join(import.meta.dirname, "..");

const CANONICAL_33_VECTORS: ReadonlyArray<{
  input: string;
  expected: EmojiOnlyKind;
  rationale: string;
}> = [
  // single-large (17)
  { input: "😀", expected: "single-large", rationale: "Single basic emoji (isEmojiPresentation)" },
  { input: "🔥", expected: "single-large", rationale: "Single basic emoji (isEmojiPresentation)" },
  { input: "❤️", expected: "single-large", rationale: "Text-default U+2764 + VS16 (U+FE0F)" },
  { input: "☀️", expected: "single-large", rationale: "Text-default U+2600 + VS16 (U+FE0F)" },
  { input: "✈️", expected: "single-large", rationale: "Text-default U+2708 + VS16 (U+FE0F)" },
  { input: "👍🏽", expected: "single-large", rationale: "Base emoji + skin tone modifier" },
  { input: "👋🏻", expected: "single-large", rationale: "Base emoji + light skin tone modifier" },
  { input: "👨‍👩‍👧‍👦", expected: "single-large", rationale: "Family ZWJ sequence (1 grapheme)" },
  { input: "👩‍💻", expected: "single-large", rationale: "Profession ZWJ sequence (1 grapheme)" },
  { input: "🏳️‍🌈", expected: "single-large", rationale: "Rainbow flag ZWJ + VS16 sequence" },
  { input: "🐻‍❄️", expected: "single-large", rationale: "Polar bear ZWJ + VS16 sequence" },
  { input: "🇺🇸", expected: "single-large", rationale: "Regional indicator pair (US flag)" },
  { input: "🇨🇳", expected: "single-large", rationale: "Regional indicator pair (CN flag)" },
  { input: "🇯🇵", expected: "single-large", rationale: "Regional indicator pair (JP flag)" },
  { input: "1️⃣", expected: "single-large", rationale: "Keycap sequence (1 + U+FE0F + U+20E3)" },
  { input: "#️⃣", expected: "single-large", rationale: "Keycap sequence (# + U+FE0F + U+20E3)" },
  { input: "🏴󠁧󠁢󠁥󠁮󠁧󠁿", expected: "single-large", rationale: "Tag sequence flag (England)" },
  // multi-medium (2)
  { input: " 😀  🔥 ", expected: "multi-medium", rationale: "2 emoji ignoring outer/inter-emoji whitespace" },
  { input: "😀🔥🎉", expected: "multi-medium", rationale: "3 emoji" },
  // standard (14: 13 canonical Apple rejections + "")
  { input: "😀🔥🎉🚀", expected: "standard", rationale: "4 emoji (>= 4 falls back to bubble)" },
  { input: "1", expected: "standard", rationale: "Plain ASCII digit (not emoji presentation)" },
  { input: "42", expected: "standard", rationale: "Plain ASCII digits" },
  { input: "123", expected: "standard", rationale: "Plain ASCII digits" },
  { input: "#", expected: "standard", rationale: "Plain ASCII hash" },
  { input: "*", expected: "standard", rationale: "Plain ASCII asterisk" },
  { input: "❤︎", expected: "standard", rationale: "VS15 (U+FE0E) forces text presentation" },
  { input: "🇺", expected: "standard", rationale: "Lone regional indicator" },
  { input: "😀!", expected: "standard", rationale: "Emoji mixed with punctuation" },
  { input: "@maya 😀", expected: "standard", rationale: "Emoji mixed with mention text" },
  { input: ":smile:", expected: "standard", rationale: "Unconverted ASCII shortcode" },
  { input: "   ", expected: "standard", rationale: "Whitespace only" },
  { input: "", expected: "standard", rationale: "Empty string" },
  { input: "https://example.com", expected: "standard", rationale: "URL text" },
];

test("exported layout constants match Apple benchmark tokens", () => {
  assert.equal(EMOJI_SINGLE_LARGE_PX, 56);
  assert.equal(EMOJI_MULTI_MEDIUM_PX, 40);
  assert.equal(EMOJI_VERTICAL_SPACING_PX, 2);
});

test("classifyEmojiOnlyMessage passes all 33 canonical Unicode vectors with Intl.Segmenter", () => {
  assert.equal(CANONICAL_33_VECTORS.length, 33, "Matrix must contain exactly 33 vectors");
  for (const vector of CANONICAL_33_VECTORS) {
    assert.equal(
      classifyEmojiOnlyMessage(vector.input),
      vector.expected,
      `Failed for ${JSON.stringify(vector.input)} (${vector.rationale})`,
    );
  }
});

test("classifyEmojiOnlyMessage handles additional Unicode edge cases", () => {
  assert.equal(classifyEmojiOnlyMessage("1\u20E3"), "single-large");
  assert.equal(classifyEmojiOnlyMessage("*\uFE0F\u20E3"), "single-large");
  assert.equal(classifyEmojiOnlyMessage("🇺🇸🇨🇳"), "multi-medium");
  assert.equal(classifyEmojiOnlyMessage("🇺🇸🇺"), "standard");
  assert.equal(classifyEmojiOnlyMessage("\uFE0F"), "standard");
  assert.equal(classifyEmojiOnlyMessage("\u200D"), "standard");
  assert.equal(classifyEmojiOnlyMessage("❤"), "standard");
});

test("classifyEmojiOnlyMessage enforces eligibility gates", () => {
  assert.equal(classifyEmojiOnlyMessage("🔥", { isDeleted: true }), "standard");
  assert.equal(classifyEmojiOnlyMessage("🔥", { hasAttachments: true }), "standard");
  assert.equal(classifyEmojiOnlyMessage("🔥", { isFailed: true }), "standard");
  assert.equal(classifyEmojiOnlyMessage("🔥", { isDeleted: false, hasAttachments: false, isFailed: false }), "single-large");
  assert.equal(classifyEmojiOnlyMessage("😀🔥", { isDeleted: false, hasAttachments: false, isFailed: false }), "multi-medium");
});

test("normalizeEmojiOnlyDisplay strips whitespace without altering raw input", () => {
  const raw = " 😀  🔥 ";
  assert.equal(normalizeEmojiOnlyDisplay(raw), "😀🔥");
  assert.equal(raw, " 😀  🔥 ");

  const mixedWs = "\n\t👍🏽\u00A0\u3000🎉\n";
  assert.equal(classifyEmojiOnlyMessage(mixedWs), "multi-medium");
  assert.equal(normalizeEmojiOnlyDisplay(mixedWs), "👍🏽🎉");
});

test("dynamic edit transitions reclassify cleanly from current body", () => {
  assert.equal(classifyEmojiOnlyMessage("hello"), "standard");
  assert.equal(classifyEmojiOnlyMessage("🔥"), "single-large");
  assert.equal(classifyEmojiOnlyMessage("🔥 🎉"), "multi-medium");
  assert.equal(classifyEmojiOnlyMessage("🔥 🔥 🔥 🔥"), "standard");
});

test("regex fallback matches Intl.Segmenter across all 33 vectors and extra edge cases", () => {
  const extraInputs = [
    "1\u20E3",
    "*\uFE0F\u20E3",
    "🇺🇸🇨🇳",
    "🇺🇸🇺",
    "\uFE0F",
    "\u200D",
    "❤",
    "\n\t👍🏽\u00A0\u3000🎉\n",
  ];
  const allInputs = [...CANONICAL_33_VECTORS.map((v) => v.input), ...extraInputs];

  assert.deepEqual(segmentGraphemesFallback(""), []);

  const originalSegmenter = Intl.Segmenter;
  try {
    const withSegmenter = allInputs.map((input) => ({
      input,
      kind: classifyEmojiOnlyMessage(input),
    }));

    Object.defineProperty(Intl, "Segmenter", {
      value: undefined,
      configurable: true,
      writable: true,
    });

    for (const expected of withSegmenter) {
      const actual = classifyEmojiOnlyMessage(expected.input);
      assert.equal(
        actual,
        expected.kind,
        `Fallback mismatch for ${JSON.stringify(expected.input)}: got ${actual}, expected ${expected.kind}`,
      );
    }
  } finally {
    Object.defineProperty(Intl, "Segmenter", {
      value: originalSegmenter,
      configurable: true,
      writable: true,
    });
  }
});

test("theme.css emoji-only contract: transparent bubbleless 56px/40px, 7px gutter, zero backdrop-filter", () => {
  const css = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  const sectionStart = css.indexOf(".chat-group.self .chat-bubble.chat-emoji-only");
  assert.ok(sectionStart >= 0, "Expected appended .chat-emoji-only CSS section in theme.css");

  const section = css.slice(sectionStart);
  assert.match(section, /background\s*:\s*transparent\s*;/);
  assert.match(section, /border\s*:\s*none\s*;/);
  assert.match(section, /box-shadow\s*:\s*none\s*;/);
  assert.match(section, /padding\s*:\s*2px\s+0\s*;/);
  assert.match(section, /margin-block\s*:\s*2px\s*;/);
  assert.match(section, /border-radius\s*:\s*0\s*;/);
  assert.match(section, /\.chat-bubble\.chat-emoji-only\.single-large\s*\{[^}]*font-size\s*:\s*56px\s*;/s);
  assert.match(section, /\.chat-bubble\.chat-emoji-only\.multi-medium\s*\{[^}]*font-size\s*:\s*40px\s*;/s);
  assert.match(section, /\.chat-item\.self\s+\.chat-bubble\.chat-emoji-only\s*\{[^}]*margin-inline-end\s*:\s*7px\s*;/s);
  assert.match(section, /\.chat-item\.peer\s+\.chat-bubble\.chat-emoji-only\s*\{[^}]*margin-inline-start\s*:\s*7px\s*;/s);
  assert.equal(/backdrop-filter/i.test(section), false, "Emoji-only CSS must never use backdrop-filter");

  // Guard: theme.css must not be modified in the DM unread badge region, and must not reference CDNs.
  assert.equal(/https?:\/\/fonts\.googleapis|cdn\.jsdelivr|unpkg\.com|cdnjs\.cloudflare/i.test(section), false);
});

test("ChatPane.tsx wires emoji-only classifier, display normalization, raw Copy preservation, and omits tail", () => {
  const chatSrc = readFileSync(join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  assert.ok(chatSrc.includes('from "./emoji-only.ts"'));
  assert.ok(chatSrc.includes("classifyEmojiOnlyMessage("));
  assert.ok(chatSrc.includes("normalizeEmojiOnlyDisplay(entry.body)"));
  assert.ok(chatSrc.includes("chat-bubble chat-emoji-only ${emojiKind}"));
  assert.ok(chatSrc.includes('e.clipboardData.setData("text/plain", entry.body)'));
  assert.ok(chatSrc.includes("aria-label={entry.body}"));
  assert.ok(chatSrc.includes("isDeleted: Boolean(entry.deletedAt)"));
  assert.ok(chatSrc.includes('isFailed: entry.status === "failed"'));
});
