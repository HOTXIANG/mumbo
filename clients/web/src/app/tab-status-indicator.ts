/**
 * Dynamic NeoMumble 5-state person-silhouette SVG favicon and document title
 * controller for Mumbo Web.
 *
 * Visual benchmark: `docs/ui-reference/tray-speaking-indicator/README.md`
 * Strict precedence: `deafened > muted > talking > idle > disconnected`.
 *
 * Zero-dependency, zero-CDN, compatible with TypeScript `strict: true`,
 * `verbatimModuleSyntax: true`, and Node >=22 native type stripping.
 */

import type { WebConnectionState } from "../index.ts";

export type WebTabIndicatorState =
  | "deafened"
  | "muted"
  | "talking"
  | "idle"
  | "disconnected";

export interface WebTabIndicatorInput {
  connectionStatus: WebConnectionState["status"];
  isMuted: boolean;
  isDeafened: boolean;
  isServerMuted?: boolean;
  isServerDeafened?: boolean;
  isLocalSpeaking: boolean;
  channelName?: string | null;
  serverName?: string | null;
}

export interface TabIconLinkLike {
  rel: string;
  type: string;
  href: string;
  getAttribute(name: string): string | null;
  setAttribute(name: string, value: string): void;
  removeAttribute(name: string): void;
}

export interface TabStatusDomAdapter {
  getTitle(): string;
  setTitle(title: string): void;
  queryIconLinks(): readonly TabIconLinkLike[];
  createIconLink(): TabIconLinkLike;
  appendToHead(link: TabIconLinkLike): void;
  removeNode(link: TabIconLinkLike): void;
}

export interface WebTabStatusBinder {
  update(input: WebTabIndicatorInput): boolean;
  dispose(): void;
}

export const DEFAULT_WEB_DOCUMENT_TITLE = "Mumbo Web";

const MANAGED_ICON_ATTR = "data-mumbo-tab-icon";
const SVG_DATA_URL_PREFIX = "data:image/svg+xml;charset=utf-8,";

const PERSON_SILHOUETTE =
  '<circle cx="16" cy="10.2" r="5.2"/>' +
  '<path d="M6.2 26.2c0-4.95 4.35-8.4 9.8-8.4s9.8 3.45 9.8 8.4c0 1-.8 1.8-1.8 1.8H8c-1 0-1.8-.8-1.8-1.8Z"/>';

const ADAPTIVE_NEUTRAL_STYLE =
  "<style>.ink{fill:#1C1C1E}" +
  "@media (prefers-color-scheme:dark){.ink{fill:#F2F2F7}}" +
  "@media (prefers-contrast:more){.ink{fill:#000000}}" +
  "@media (prefers-color-scheme:dark) and (prefers-contrast:more){.ink{fill:#FFFFFF}}</style>";

const BADGE_CONTRAST_STYLE =
  "<style>@media (prefers-contrast:more){.moat{stroke:#000;stroke-width:1.4}}</style>";

const TALKING_GLOW_STYLE =
  "<style>@media (prefers-contrast:more){.glow-core{stop-opacity:0.88}.glow-inner{stop-opacity:0.62}}</style>";

const STATE_SVG_CACHE = new Map<WebTabIndicatorState, string>();
const STATE_DATA_URL_CACHE = new Map<WebTabIndicatorState, string>();

const CONTROL_AND_WHITESPACE_RE = /[\u0000-\u001f\u007f\s]+/g;

function sanitizeTitleSegment(value: string | null | undefined): string {
  if (typeof value !== "string") return "";
  return value.replace(CONTROL_AND_WHITESPACE_RE, " ").trim();
}

export function resolveWebTabIndicatorState(
  input: WebTabIndicatorInput,
): WebTabIndicatorState {
  if (input.connectionStatus !== "connected") {
    return "disconnected";
  }
  if (input.isDeafened || input.isServerDeafened === true) {
    return "deafened";
  }
  if (input.isMuted || input.isServerMuted === true) {
    return "muted";
  }
  if (input.isLocalSpeaking) {
    return "talking";
  }
  return "idle";
}

export function formatWebTabTitle(
  input: WebTabIndicatorInput,
  state?: WebTabIndicatorState,
): string {
  const resolved = state ?? resolveWebTabIndicatorState(input);
  if (resolved === "disconnected") {
    return DEFAULT_WEB_DOCUMENT_TITLE;
  }

  const label =
    sanitizeTitleSegment(input.channelName) ||
    sanitizeTitleSegment(input.serverName) ||
    "Voice";

  switch (resolved) {
    case "talking":
      return `● ${label} — Mumbo`;
    case "muted":
      return `${label} (Muted) — Mumbo`;
    case "deafened":
      return `${label} (Deafened) — Mumbo`;
    case "idle":
      return `${label} — Mumbo`;
  }
}

function buildPersonFaviconSvg(state: WebTabIndicatorState): string {
  switch (state) {
    case "talking":
      return (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32" width="32" height="32" role="img">' +
        "<title>Mumbo — Talking</title>" +
        "<defs>" +
        '<radialGradient id="mumbo-glow" cx="50%" cy="50%" r="50%">' +
        '<stop class="glow-core" offset="0%" stop-color="#34C759" stop-opacity="0.72"/>' +
        '<stop class="glow-inner" offset="48%" stop-color="#34C759" stop-opacity="0.38"/>' +
        '<stop offset="78%" stop-color="#34C759" stop-opacity="0.12"/>' +
        '<stop offset="100%" stop-color="#34C759" stop-opacity="0"/>' +
        "</radialGradient>" +
        "</defs>" +
        TALKING_GLOW_STYLE +
        '<circle cx="16" cy="16" r="15.5" fill="url(#mumbo-glow)"/>' +
        '<g fill="#34C759">' +
        '<g transform="translate(16 16) scale(0.88) translate(-16 -16)" ' +
        'fill-opacity="0.32" stroke="#34C759" stroke-width="2.4" stroke-opacity="0.36" stroke-linejoin="round">' +
        PERSON_SILHOUETTE +
        "</g>" +
        '<g transform="translate(16 16) scale(0.88) translate(-16 -16)">' +
        PERSON_SILHOUETTE +
        "</g>" +
        "</g>" +
        "</svg>"
      );
    case "muted":
      return (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32" width="32" height="32" role="img">' +
        "<title>Mumbo — Muted</title>" +
        "<defs>" +
        '<mask id="mumbo-knockout">' +
        '<rect width="32" height="32" fill="#fff"/>' +
        '<circle class="moat" cx="23" cy="22.8" r="7.4" fill="#000"/>' +
        "</mask>" +
        '<mask id="mumbo-mic-slash">' +
        '<rect width="32" height="32" fill="#fff"/>' +
        '<line x1="18.2" y1="18.2" x2="27.8" y2="27.4" stroke="#000" stroke-width="3" stroke-linecap="round"/>' +
        "</mask>" +
        "</defs>" +
        BADGE_CONTRAST_STYLE +
        '<g mask="url(#mumbo-knockout)">' +
        '<g transform="translate(-2 -1.2)" fill="#FF9500">' +
        PERSON_SILHOUETTE +
        "</g>" +
        "</g>" +
        '<g fill="#FF9500" stroke="#FF9500" stroke-linecap="round" stroke-linejoin="round">' +
        '<g mask="url(#mumbo-mic-slash)">' +
        '<rect x="21" y="17.8" width="4" height="6.8" rx="2" stroke="none"/>' +
        '<path d="M19.3 22.7a3.7 3.7 0 0 0 7.4 0" fill="none" stroke-width="1.5"/>' +
        '<line x1="23" y1="26.4" x2="23" y2="28.3" fill="none" stroke-width="1.5"/>' +
        '<line x1="21.1" y1="28.3" x2="24.9" y2="28.3" fill="none" stroke-width="1.5"/>' +
        "</g>" +
        '<line x1="18.2" y1="18.2" x2="27.8" y2="27.4" fill="none" stroke-width="1.8"/>' +
        "</g>" +
        "</svg>"
      );
    case "deafened":
      return (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32" width="32" height="32" role="img">' +
        "<title>Mumbo — Deafened</title>" +
        "<defs>" +
        '<mask id="mumbo-knockout">' +
        '<rect width="32" height="32" fill="#fff"/>' +
        '<circle class="moat" cx="23" cy="22.8" r="7.4" fill="#000"/>' +
        "</mask>" +
        '<mask id="mumbo-speaker-slash">' +
        '<rect width="32" height="32" fill="#fff"/>' +
        '<line x1="18.2" y1="18.2" x2="27.8" y2="27.4" stroke="#000" stroke-width="3" stroke-linecap="round"/>' +
        "</mask>" +
        "</defs>" +
        BADGE_CONTRAST_STYLE +
        '<g mask="url(#mumbo-knockout)">' +
        '<g transform="translate(-2 -1.2)" fill="#FF3B30">' +
        PERSON_SILHOUETTE +
        "</g>" +
        "</g>" +
        '<g fill="#FF3B30" stroke="#FF3B30" stroke-linecap="round" stroke-linejoin="round">' +
        '<g mask="url(#mumbo-speaker-slash)">' +
        '<path d="M18.1 21h2.2l2.9-2.5v8.6l-2.9-2.5h-2.2a.6.6 0 0 1-.6-.6v-2.4a.6.6 0 0 1 .6-.6Z" stroke="none"/>' +
        '<path d="M25.2 20.6a3.1 3.1 0 0 1 0 4.4" fill="none" stroke-width="1.4"/>' +
        '<path d="M26.8 19a5.4 5.4 0 0 1 0 7.6" fill="none" stroke-width="1.4"/>' +
        "</g>" +
        '<line x1="18.2" y1="18.2" x2="27.8" y2="27.4" fill="none" stroke-width="1.8"/>' +
        "</g>" +
        "</svg>"
      );
    case "disconnected":
      return (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32" width="32" height="32" role="img">' +
        "<title>Mumbo — Disconnected</title>" +
        ADAPTIVE_NEUTRAL_STYLE +
        '<g class="ink" opacity="0.45">' +
        PERSON_SILHOUETTE +
        "</g>" +
        "</svg>"
      );
    case "idle":
      return (
        '<svg xmlns="http://www.w3.org/2000/svg" viewBox="0 0 32 32" width="32" height="32" role="img">' +
        "<title>Mumbo — Connected</title>" +
        ADAPTIVE_NEUTRAL_STYLE +
        '<g class="ink">' +
        PERSON_SILHOUETTE +
        "</g>" +
        "</svg>"
      );
  }
}

export function renderPersonFaviconSvg(state: WebTabIndicatorState): string {
  const cached = STATE_SVG_CACHE.get(state);
  if (cached !== undefined) return cached;
  const svg = buildPersonFaviconSvg(state);
  STATE_SVG_CACHE.set(state, svg);
  return svg;
}

export function renderPersonFaviconDataUrl(state: WebTabIndicatorState): string {
  const cached = STATE_DATA_URL_CACHE.get(state);
  if (cached !== undefined) return cached;
  const dataUrl = `${SVG_DATA_URL_PREFIX}${encodeURIComponent(renderPersonFaviconSvg(state))}`;
  STATE_DATA_URL_CACHE.set(state, dataUrl);
  return dataUrl;
}

function createNoopDomAdapter(): TabStatusDomAdapter {
  return {
    getTitle: () => DEFAULT_WEB_DOCUMENT_TITLE,
    setTitle: () => undefined,
    queryIconLinks: () => [],
    createIconLink: () => ({
      rel: "icon",
      type: "image/svg+xml",
      href: "",
      getAttribute: () => null,
      setAttribute: () => undefined,
      removeAttribute: () => undefined,
    }),
    appendToHead: () => undefined,
    removeNode: () => undefined,
  };
}

function createBrowserDomAdapter(): TabStatusDomAdapter {
  if (typeof document === "undefined") {
    return createNoopDomAdapter();
  }
  return {
    getTitle: () => document.title,
    setTitle: (title) => {
      document.title = title;
    },
    queryIconLinks: () => {
      const head = document.head;
      if (!head) return [];
      return Array.from(
        head.querySelectorAll<HTMLLinkElement>(
          `link[rel~="icon"], link[${MANAGED_ICON_ATTR}="true"]`,
        ),
      );
    },
    createIconLink: () => document.createElement("link"),
    appendToHead: (link) => {
      document.head?.appendChild(link as unknown as Node);
    },
    removeNode: (link) => {
      (link as unknown as { remove?: () => void }).remove?.();
    },
  };
}

interface AdoptedLinkSnapshot {
  link: TabIconLinkLike;
  prevRel: string | null;
  prevType: string | null;
  prevHref: string | null;
  prevSizes: string | null;
  prevManagedAttr: string | null;
}

function restoreAttribute(
  link: TabIconLinkLike,
  name: string,
  prevValue: string | null,
): void {
  if (prevValue === null) {
    link.removeAttribute(name);
  } else {
    link.setAttribute(name, prevValue);
  }
}

export function createWebTabStatusBinder(
  adapter?: TabStatusDomAdapter,
): WebTabStatusBinder {
  const dom = adapter ?? createBrowserDomAdapter();
  let disposed = false;
  let originalTitle: string | null = null;
  let managedLink: TabIconLinkLike | null = null;
  let createdLink = false;
  let adoptedSnapshot: AdoptedLinkSnapshot | null = null;
  let lastState: WebTabIndicatorState | null = null;
  let lastTitle: string | null = null;

  const ensureInitialized = (): TabIconLinkLike => {
    if (originalTitle === null) {
      originalTitle = dom.getTitle() || DEFAULT_WEB_DOCUMENT_TITLE;
    }
    if (managedLink !== null) {
      return managedLink;
    }

    const existingLinks = dom.queryIconLinks();
    const existingManaged = existingLinks.find(
      (link) => link.getAttribute(MANAGED_ICON_ATTR) === "true",
    );
    const candidate = existingManaged ?? existingLinks[0] ?? null;

    if (candidate !== null) {
      adoptedSnapshot = {
        link: candidate,
        prevRel: candidate.getAttribute("rel"),
        prevType: candidate.getAttribute("type"),
        prevHref: candidate.getAttribute("href"),
        prevSizes: candidate.getAttribute("sizes"),
        prevManagedAttr: candidate.getAttribute(MANAGED_ICON_ATTR),
      };
      candidate.setAttribute(MANAGED_ICON_ATTR, "true");
      managedLink = candidate;
      createdLink = false;
      return candidate;
    }

    const created = dom.createIconLink();
    created.rel = "icon";
    created.type = "image/svg+xml";
    created.setAttribute(MANAGED_ICON_ATTR, "true");
    created.setAttribute("sizes", "any");
    dom.appendToHead(created);
    managedLink = created;
    createdLink = true;
    return created;
  };

  return {
    update(input: WebTabIndicatorInput): boolean {
      if (disposed) return false;

      const nextState = resolveWebTabIndicatorState(input);
      const nextTitle = formatWebTabTitle(input, nextState);

      if (lastState === nextState && lastTitle === nextTitle) {
        return false;
      }

      const link = ensureInitialized();

      if (lastState !== nextState) {
        link.rel = "icon";
        link.type = "image/svg+xml";
        link.setAttribute("sizes", "any");
        link.href = renderPersonFaviconDataUrl(nextState);
      }

      if (lastTitle !== nextTitle) {
        dom.setTitle(nextTitle);
      }

      lastState = nextState;
      lastTitle = nextTitle;
      return true;
    },

    dispose(): void {
      if (disposed) return;
      disposed = true;

      if (originalTitle !== null) {
        dom.setTitle(originalTitle || DEFAULT_WEB_DOCUMENT_TITLE);
      }

      if (createdLink && managedLink !== null) {
        dom.removeNode(managedLink);
      } else if (adoptedSnapshot !== null) {
        const snap = adoptedSnapshot;
        restoreAttribute(snap.link, "rel", snap.prevRel);
        restoreAttribute(snap.link, "type", snap.prevType);
        restoreAttribute(snap.link, "href", snap.prevHref);
        restoreAttribute(snap.link, "sizes", snap.prevSizes);
        restoreAttribute(snap.link, MANAGED_ICON_ATTR, snap.prevManagedAttr);
      }

      originalTitle = null;
      managedLink = null;
      createdLink = false;
      adoptedSnapshot = null;
      lastState = null;
      lastTitle = null;
    },
  };
}
