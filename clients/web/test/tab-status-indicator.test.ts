import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import {
  DEFAULT_WEB_DOCUMENT_TITLE,
  createWebTabStatusBinder,
  formatWebTabTitle,
  renderPersonFaviconDataUrl,
  renderPersonFaviconSvg,
  resolveWebTabIndicatorState,
} from "../src/app/tab-status-indicator.ts";
import type {
  TabIconLinkLike,
  TabStatusDomAdapter,
  WebTabIndicatorInput,
  WebTabIndicatorState,
} from "../src/app/tab-status-indicator.ts";

const TEST_DIR = dirname(fileURLToPath(import.meta.url));
const WEB_ROOT = join(TEST_DIR, "..");
const SVG_DATA_URL_PREFIX = "data:image/svg+xml;charset=utf-8,";
const ALL_STATES: readonly WebTabIndicatorState[] = [
  "deafened",
  "muted",
  "talking",
  "idle",
  "disconnected",
];

class FakeIconLink implements TabIconLinkLike {
  private readonly attrs = new Map<string, string>();

  constructor(initial?: Record<string, string>) {
    if (initial) {
      for (const [k, v] of Object.entries(initial)) {
        this.attrs.set(k.toLowerCase(), v);
      }
    }
  }

  get rel(): string {
    return this.attrs.get("rel") ?? "";
  }
  set rel(value: string) {
    this.setAttribute("rel", value);
  }

  get type(): string {
    return this.attrs.get("type") ?? "";
  }
  set type(value: string) {
    this.setAttribute("type", value);
  }

  get href(): string {
    return this.attrs.get("href") ?? "";
  }
  set href(value: string) {
    this.setAttribute("href", value);
  }

  getAttribute(name: string): string | null {
    return this.attrs.get(name.toLowerCase()) ?? null;
  }

  setAttribute(name: string, value: string): void {
    this.attrs.set(name.toLowerCase(), value);
  }

  removeAttribute(name: string): void {
    this.attrs.delete(name.toLowerCase());
  }
}

class FakeTabDomAdapter implements TabStatusDomAdapter {
  title: string;
  links: FakeIconLink[];
  titleWrites = 0;
  hrefWrites = 0;
  createCalls = 0;
  appendCalls = 0;
  removeCalls = 0;
  private readonly trackedLinks = new WeakSet<FakeIconLink>();

  constructor(options?: { title?: string; existingLinks?: FakeIconLink[] }) {
    this.title = options?.title ?? DEFAULT_WEB_DOCUMENT_TITLE;
    this.links = options?.existingLinks ? [...options.existingLinks] : [];
    for (const link of this.links) {
      this.instrumentLink(link);
    }
  }

  private instrumentLink(link: FakeIconLink): void {
    if (this.trackedLinks.has(link)) return;
    this.trackedLinks.add(link);
    const origSetAttr = link.setAttribute.bind(link);
    link.setAttribute = (name: string, value: string) => {
      if (name.toLowerCase() === "href") {
        this.hrefWrites += 1;
      }
      origSetAttr(name, value);
    };
  }

  getTitle(): string {
    return this.title;
  }

  setTitle(title: string): void {
    this.title = title;
    this.titleWrites += 1;
  }

  queryIconLinks(): readonly TabIconLinkLike[] {
    return this.links;
  }

  createIconLink(): TabIconLinkLike {
    this.createCalls += 1;
    const link = new FakeIconLink();
    this.instrumentLink(link);
    return link;
  }

  appendToHead(link: TabIconLinkLike): void {
    this.appendCalls += 1;
    this.links.push(link as FakeIconLink);
  }

  removeNode(link: TabIconLinkLike): void {
    this.removeCalls += 1;
    this.links = this.links.filter((item) => item !== link);
  }

  resetCounters(): void {
    this.titleWrites = 0;
    this.hrefWrites = 0;
    this.createCalls = 0;
    this.appendCalls = 0;
    this.removeCalls = 0;
  }
}

function makeInput(overrides?: Partial<WebTabIndicatorInput>): WebTabIndicatorInput {
  return {
    connectionStatus: "connected",
    isMuted: false,
    isDeafened: false,
    isLocalSpeaking: false,
    channelName: "Lobby",
    serverName: "Acme Voice",
    ...overrides,
  };
}

test("resolveWebTabIndicatorState enforces strict 5-state precedence", () => {
  // Disconnected overrides every other flag.
  for (const status of ["disconnected", "connecting", "failed"] as const) {
    assert.equal(
      resolveWebTabIndicatorState(
        makeInput({
          connectionStatus: status,
          isDeafened: true,
          isServerDeafened: true,
          isMuted: true,
          isServerMuted: true,
          isLocalSpeaking: true,
        }),
      ),
      "disconnected",
    );
  }

  // Local or server deafened overrides muted and speaking.
  assert.equal(
    resolveWebTabIndicatorState(
      makeInput({ isDeafened: true, isMuted: true, isLocalSpeaking: true }),
    ),
    "deafened",
  );
  assert.equal(
    resolveWebTabIndicatorState(
      makeInput({ isServerDeafened: true, isMuted: false, isLocalSpeaking: true }),
    ),
    "deafened",
  );

  // Local or server muted overrides speaking.
  assert.equal(
    resolveWebTabIndicatorState(
      makeInput({ isMuted: true, isLocalSpeaking: true }),
    ),
    "muted",
  );
  assert.equal(
    resolveWebTabIndicatorState(
      makeInput({ isServerMuted: true, isLocalSpeaking: true }),
    ),
    "muted",
  );

  // Talking beats idle when connected and neither deafened nor muted.
  assert.equal(
    resolveWebTabIndicatorState(
      makeInput({ isLocalSpeaking: true, isServerMuted: false, isServerDeafened: false }),
    ),
    "talking",
  );

  // Idle when connected and silent.
  assert.equal(resolveWebTabIndicatorState(makeInput()), "idle");
});

test("formatWebTabTitle formats all 5 states, fallbacks, and sanitizes control whitespace", () => {
  assert.equal(
    formatWebTabTitle(makeInput({ connectionStatus: "disconnected" })),
    DEFAULT_WEB_DOCUMENT_TITLE,
  );
  assert.equal(
    formatWebTabTitle(makeInput({ connectionStatus: "connecting" })),
    DEFAULT_WEB_DOCUMENT_TITLE,
  );
  assert.equal(
    formatWebTabTitle(makeInput({ isLocalSpeaking: true, channelName: "Ops" })),
    "● Ops — Mumbo",
  );
  assert.equal(
    formatWebTabTitle(makeInput({ isMuted: true, channelName: "Ops" })),
    "Ops (Muted) — Mumbo",
  );
  assert.equal(
    formatWebTabTitle(makeInput({ isDeafened: true, channelName: "Ops" })),
    "Ops (Deafened) — Mumbo",
  );
  assert.equal(
    formatWebTabTitle(makeInput({ channelName: "Ops" })),
    "Ops — Mumbo",
  );

  // Fallbacks: channelName -> serverName -> "Voice".
  assert.equal(
    formatWebTabTitle(makeInput({ channelName: "   \n\t ", serverName: "Studio" })),
    "Studio — Mumbo",
  );
  assert.equal(
    formatWebTabTitle(makeInput({ channelName: null, serverName: "   " })),
    "Voice — Mumbo",
  );

  // Newlines and repeated whitespace collapse cleanly.
  assert.equal(
    formatWebTabTitle(
      makeInput({ isLocalSpeaking: true, channelName: "  Team\r\n  Room\t1\u0007 " }),
    ),
    "● Team Room 1 — Mumbo",
  );

  // Explicit state parameter overrides input state resolution.
  assert.equal(
    formatWebTabTitle(makeInput({ isMuted: true, channelName: "Ops" }), "idle"),
    "Ops — Mumbo",
  );
});

test("SVG person favicons match tokens, accessibility, zero-CDN, and caching invariants", () => {
  for (const state of ALL_STATES) {
    const svg = renderPersonFaviconSvg(state);
    const dataUrl = renderPersonFaviconDataUrl(state);

    assert.ok(
      dataUrl.startsWith(SVG_DATA_URL_PREFIX),
      `${state} data URL must use utf-8 svg prefix`,
    );
    const decoded = decodeURIComponent(dataUrl.slice(SVG_DATA_URL_PREFIX.length));
    assert.equal(decoded, svg, `${state} decoded data URL must match SVG output`);

    assert.match(svg, /^<svg\s+[^>]*xmlns="http:\/\/www\.w3\.org\/2000\/svg"/);
    assert.match(svg, /viewBox="0 0 32 32"/);
    assert.match(svg, /role="img"/);
    assert.match(svg, /<title>Mumbo — .+?<\/title>/);
    assert.ok(svg.endsWith("</svg>"), `${state} SVG must close cleanly`);

    // Zero-CDN: only the required W3C xmlns attribute may contain http(s)://.
    const withoutXmlns = svg.replace('xmlns="http://www.w3.org/2000/svg"', "");
    assert.equal(
      /https?:\/\//i.test(withoutXmlns),
      false,
      `${state} SVG must not contain external http(s) URLs`,
    );

    // No SMIL/animation loops.
    assert.equal(/<animate/i.test(svg), false, `${state} SVG must not animate`);

    // Caching returns exact same string reference/value.
    assert.equal(renderPersonFaviconSvg(state), svg);
    assert.equal(renderPersonFaviconDataUrl(state), dataUrl);
  }

  // Exact semantic tokens and accessibility shapes per docs/ui-reference/tray-speaking-indicator/README.md.
  const talkingSvg = renderPersonFaviconSvg("talking");
  assert.match(talkingSvg, /#34C759/);
  assert.match(talkingSvg, /<radialGradient\b/);
  assert.match(talkingSvg, /Mumbo — Talking/);
  assert.match(talkingSvg, /prefers-contrast:\s*more/);

  const mutedSvg = renderPersonFaviconSvg("muted");
  assert.match(mutedSvg, /#FF9500/);
  assert.match(mutedSvg, /mumbo-mic-slash/);
  assert.match(mutedSvg, /mumbo-knockout/);
  assert.match(mutedSvg, /Mumbo — Muted/);

  const deafenedSvg = renderPersonFaviconSvg("deafened");
  assert.match(deafenedSvg, /#FF3B30/);
  assert.match(deafenedSvg, /mumbo-speaker-slash/);
  assert.match(deafenedSvg, /mumbo-knockout/);
  assert.match(deafenedSvg, /Mumbo — Deafened/);

  const idleSvg = renderPersonFaviconSvg("idle");
  assert.match(idleSvg, /@media\s*\(prefers-color-scheme:\s*dark\)/);
  assert.match(idleSvg, /prefers-contrast:\s*more/);
  assert.match(idleSvg, /Mumbo — Connected/);

  const disconnectedSvg = renderPersonFaviconSvg("disconnected");
  assert.match(disconnectedSvg, /@media\s*\(prefers-color-scheme:\s*dark\)/);
  assert.match(disconnectedSvg, /opacity="0\.45"/);
  assert.match(disconnectedSvg, /Mumbo — Disconnected/);

  // Keep clients/web/index.html strictly zero-CDN.
  const indexHtml = readFileSync(join(WEB_ROOT, "index.html"), "utf8");
  assert.equal(
    /https?:\/\//i.test(indexHtml),
    false,
    "clients/web/index.html must contain zero http(s) URLs",
  );
});

test("createWebTabStatusBinder creates, reuses, deduplicates, and disposes icon link cleanly", () => {
  const dom = new FakeTabDomAdapter({ title: "Initial Title" });
  const binder = createWebTabStatusBinder(dom);

  // First update creates and appends one managed icon link.
  assert.equal(binder.update(makeInput({ connectionStatus: "disconnected" })), true);
  assert.equal(dom.createCalls, 1);
  assert.equal(dom.appendCalls, 1);
  assert.equal(dom.links.length, 1);
  assert.equal(dom.title, DEFAULT_WEB_DOCUMENT_TITLE);
  assert.equal(dom.links[0]!.rel, "icon");
  assert.equal(dom.links[0]!.type, "image/svg+xml");
  assert.equal(dom.links[0]!.getAttribute("data-mumbo-tab-icon"), "true");
  assert.equal(dom.links[0]!.href, renderPersonFaviconDataUrl("disconnected"));

  // Duplicate resolved state & title cause zero DOM mutations.
  dom.resetCounters();
  assert.equal(
    binder.update(makeInput({ connectionStatus: "disconnected", channelName: "Ignored" })),
    false,
  );
  assert.equal(
    binder.update(makeInput({ connectionStatus: "connecting", isLocalSpeaking: true })),
    false,
  );
  assert.equal(dom.titleWrites, 0);
  assert.equal(dom.hrefWrites, 0);
  assert.equal(dom.createCalls, 0);

  // Connected idle reuses the existing managed link.
  dom.resetCounters();
  assert.equal(binder.update(makeInput({ channelName: "General" })), true);
  assert.equal(dom.createCalls, 0);
  assert.equal(dom.appendCalls, 0);
  assert.equal(dom.title, "General — Mumbo");
  assert.equal(dom.titleWrites, 1);
  assert.equal(dom.hrefWrites, 1);
  assert.equal(dom.links[0]!.href, renderPersonFaviconDataUrl("idle"));

  // Repeating identical connected idle input (e.g., remote speaker churn) writes nothing.
  dom.resetCounters();
  assert.equal(binder.update(makeInput({ channelName: "General" })), false);
  assert.equal(dom.titleWrites, 0);
  assert.equal(dom.hrefWrites, 0);

  // Channel rename updates title only without rewriting favicon href.
  dom.resetCounters();
  assert.equal(binder.update(makeInput({ channelName: "Raid" })), true);
  assert.equal(dom.title, "Raid — Mumbo");
  assert.equal(dom.titleWrites, 1);
  assert.equal(dom.hrefWrites, 0);

  // Server rename while channelName is null updates title only.
  dom.resetCounters();
  assert.equal(
    binder.update(makeInput({ channelName: null, serverName: "Guild A" })),
    true,
  );
  assert.equal(dom.title, "Guild A — Mumbo");
  assert.equal(dom.titleWrites, 1);
  assert.equal(dom.hrefWrites, 0);

  dom.resetCounters();
  assert.equal(
    binder.update(makeInput({ channelName: null, serverName: "Guild B" })),
    true,
  );
  assert.equal(dom.title, "Guild B — Mumbo");
  assert.equal(dom.titleWrites, 1);
  assert.equal(dom.hrefWrites, 0);

  // State transitions update favicon and title.
  dom.resetCounters();
  assert.equal(
    binder.update(makeInput({ channelName: "Raid", isLocalSpeaking: true })),
    true,
  );
  assert.equal(dom.title, "● Raid — Mumbo");
  assert.equal(dom.links[0]!.href, renderPersonFaviconDataUrl("talking"));

  assert.equal(
    binder.update(makeInput({ channelName: "Raid", isMuted: true, isLocalSpeaking: true })),
    true,
  );
  assert.equal(dom.title, "Raid (Muted) — Mumbo");
  assert.equal(dom.links[0]!.href, renderPersonFaviconDataUrl("muted"));

  assert.equal(
    binder.update(
      makeInput({
        channelName: "Raid",
        isDeafened: true,
        isMuted: true,
        isLocalSpeaking: true,
      }),
    ),
    true,
  );
  assert.equal(dom.title, "Raid (Deafened) — Mumbo");
  assert.equal(dom.links[0]!.href, renderPersonFaviconDataUrl("deafened"));

  // Dispose restores original title and removes created icon link.
  binder.dispose();
  assert.equal(dom.title, "Initial Title");
  assert.equal(dom.removeCalls, 1);
  assert.equal(dom.links.length, 0);

  // Updates and repeated dispose after disposal are no-ops.
  dom.resetCounters();
  assert.equal(binder.update(makeInput({ channelName: "Raid", isLocalSpeaking: true })), false);
  binder.dispose();
  assert.equal(dom.titleWrites, 0);
  assert.equal(dom.hrefWrites, 0);
  assert.equal(dom.removeCalls, 0);
});

test("createWebTabStatusBinder adopts existing icon link and restores its attributes on dispose", () => {
  const existing = new FakeIconLink({
    rel: "shortcut icon",
    type: "image/png",
    href: "/custom.png",
  });
  const dom = new FakeTabDomAdapter({ title: "", existingLinks: [existing] });
  const binder = createWebTabStatusBinder(dom);

  assert.equal(binder.update(makeInput({ channelName: "Lounge", isLocalSpeaking: true })), true);
  assert.equal(dom.createCalls, 0);
  assert.equal(dom.appendCalls, 0);
  assert.equal(dom.links.length, 1);
  assert.equal(existing.rel, "icon");
  assert.equal(existing.type, "image/svg+xml");
  assert.equal(existing.href, renderPersonFaviconDataUrl("talking"));
  assert.equal(existing.getAttribute("data-mumbo-tab-icon"), "true");

  binder.dispose();
  assert.equal(dom.removeCalls, 0);
  assert.equal(dom.links.length, 1);
  assert.equal(dom.title, DEFAULT_WEB_DOCUMENT_TITLE);
  assert.equal(existing.rel, "shortcut icon");
  assert.equal(existing.type, "image/png");
  assert.equal(existing.href, "/custom.png");
  assert.equal(existing.getAttribute("sizes"), null);
  assert.equal(existing.getAttribute("data-mumbo-tab-icon"), null);
});
