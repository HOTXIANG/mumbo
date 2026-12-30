import assert from "node:assert/strict";
import { readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { LiveKitWebVoiceTransport } from "../src/index.ts";
import type { LiveKitEventHandler, LiveKitRoomFactory, LiveKitRoomLike } from "../src/index.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import {
  classifyGlobalErrorEvent,
  classifyUnhandledRejection,
  createFatalErrorState,
} from "../src/app/error-boundary-state.ts";
import {
  DIAGNOSTIC_BUNDLE_FILENAME,
  MAX_CRASH_STACK_FRAMES,
  MAX_DIAGNOSTIC_BUNDLE_BYTES,
  REDACTED_IP,
  REDACTED_VALUE,
  RESETTABLE_PREFERENCE_STORAGE_KEYS,
  buildRedactedDiagnosticBundle,
  coerceCoarsePlatform,
  coerceUserAgentFamily,
  doubleRedactText,
  getDiagnosticUiLabels,
  normalizeCrashBreadcrumb,
  redactDiagnosticsMetadata,
  redactDiagnosticsText,
  resetLocalPreferences,
  serializeRedactedDiagnosticBundle,
} from "../src/diagnostics.ts";
import type { DiagnosticsStorageLike } from "../src/diagnostics.ts";
import {
  DEFAULT_AUTO_CHECK_INTERVAL_MS,
  shouldRenderFloatingUpdatePrompt,
  shouldShowUpdatePrompt,
} from "../src/update-checker.ts";
import type { UpdateManifest, UpdateStorageLike } from "../src/update-checker.ts";

const TEST_DIR = dirname(fileURLToPath(import.meta.url));
const WEB_ROOT = join(TEST_DIR, "..");
const REPO_ROOT = join(WEB_ROOT, "../..");
const FIXTURES_DIR = join(REPO_ROOT, "protocol/fixtures/update-manifest");

class MemoryStorage implements UpdateStorageLike, DiagnosticsStorageLike {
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
  localParticipant = {
    identity: "alice",
    setMicrophoneEnabled: async () => undefined,
  };
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();
  async connect(): Promise<void> {}
  async disconnect(): Promise<void> {}
  on(event: string, handler: LiveKitEventHandler): unknown {
    const set = this.handlers.get(event) ?? new Set<LiveKitEventHandler>();
    set.add(handler);
    this.handlers.set(event, set);
    return this;
  }
  off(event: string, handler: LiveKitEventHandler): unknown {
    this.handlers.get(event)?.delete(handler);
    return this;
  }
}

function makeRoomFactory(): LiveKitRoomFactory {
  return { createRoom: () => new FakeRoom() };
}

function loadSampleManifest(): UpdateManifest {
  return JSON.parse(readFileSync(join(FIXTURES_DIR, "manifest.sample.json"), "utf8")) as UpdateManifest;
}

function makeJsonResponse(body: unknown): Response {
  return new Response(JSON.stringify(body), {
    status: 200,
    headers: { "content-type": "application/json" },
  });
}

test("redacts auth headers, cookies, JWTs, secrets, DM bodies, and peer IDs while preserving safe keys", () => {
  const sampleJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJhIn0.c2lnbmF0dXJlMTIz";
  const raw = [
    `Authorization: Bearer super_secret_token`,
    `Authorization: Basic dXNlcjpwYXNzMTIz`,
    `Cookie: session_id=abc123; csrf=xyz789`,
    `Set-Cookie: sid=s999; Expires=Wed, 01 Jan 2027 00:00:00 GMT; HttpOnly`,
    `LIVEKIT_API_SECRET=lk_secret_value`,
    `MUMBO_MCP_AUTH_TOKEN="mcp_tok_value"`,
    `MUMBO_ADMIN_BOOTSTRAP_TOKEN=boot_secret`,
    `peer_id=u_peer_secret`,
    `"dm_body": "he said \\"private\\" message"`,
    `message_body="top secret body"`,
    `body=sensitive_inline_body`,
    `content="sensitive content text"`,
    `jwt=${sampleJwt}`,
    `https://alice:pw123@example.invalid/ws?token=abc#frag`,
    `wss://example.invalid/rtc?access_token=${sampleJwt}`,
    `client=192.0.2.42 ipv6=2001:db8::1`,
    `channel_id=ch-42 token_count=7 identity=alice`,
  ].join("\n");

  const redacted = redactDiagnosticsText(raw);
  for (const forbidden of [
    "super_secret_token",
    "dXNlcjpwYXNzMTIz",
    "abc123",
    "xyz789",
    "s999",
    "lk_secret_value",
    "mcp_tok_value",
    "boot_secret",
    "u_peer_secret",
    "private",
    "top secret body",
    "sensitive_inline_body",
    "sensitive content text",
    sampleJwt,
    "pw123",
    "token=abc",
    "#frag",
    "192.0.2.42",
    "2001:db8::1",
  ]) {
    assert.equal(redacted.includes(forbidden), false, `Expected "${forbidden}" to be redacted`);
  }

  assert.ok(redacted.includes(REDACTED_VALUE));
  assert.ok(redacted.includes(REDACTED_IP));
  assert.ok(redacted.includes("channel_id=ch-42"));
  assert.ok(redacted.includes("token_count=7"));
  assert.ok(redacted.includes("identity=alice"));

  // Idempotency guarantee.
  assert.equal(redactDiagnosticsText(redacted), redacted);
  assert.equal(doubleRedactText(raw), doubleRedactText(doubleRedactText(raw)));

  const meta = redactDiagnosticsMetadata({
    channel_id: "ch-42",
    token_count: "7",
    identity: "alice",
    peer_id: "u_999",
    dm_body: "secret dm",
    message_body: "secret msg",
    body: "secret body",
    content: "secret content",
    cookie: "sid=abc",
    set_cookie: "sid=xyz",
    mumbo_admin_bootstrap_token: "boot123",
    "mumbo.web.authSession.v1": '{"accessToken":"should_be_dropped"}',
    note: `See https://example.invalid/feed?sig=TOPSECRET`,
  });
  assert.equal(meta.channel_id, "ch-42");
  assert.equal(meta.token_count, "7");
  assert.equal(meta.identity, "alice");
  assert.equal(meta.peer_id, REDACTED_VALUE);
  assert.equal(meta.dm_body, REDACTED_VALUE);
  assert.equal(meta.message_body, REDACTED_VALUE);
  assert.equal(meta.body, REDACTED_VALUE);
  assert.equal(meta.content, REDACTED_VALUE);
  assert.equal(meta.cookie, REDACTED_VALUE);
  assert.equal(meta.set_cookie, REDACTED_VALUE);
  assert.equal(meta.mumbo_admin_bootstrap_token, REDACTED_VALUE);
  assert.equal("mumbo.web.authSession.v1" in meta, false);
  assert.equal(meta.note.includes("TOPSECRET"), false);
});

test("buildRedactedDiagnosticBundle double-redacts, omits authSession/raw UA/custom URL, and bounds payload size", () => {
  const sampleJwt = "eyJhbGciOiJIUzI1NiJ9.eyJzdWIiOiJ1c2VyIn0.c2lnbmF0dXJlNDU2";
  const oversizedFrames = Array.from(
    { length: 40 },
    (_, i) => `at frame${i} (https://example.invalid/app.js?token=leak${i}:10:${i})`,
  );
  const breadcrumb = normalizeCrashBreadcrumb({
    source: "error_boundary",
    name: "RenderError",
    message: `Crash with peer_id=peer_secret dm_body="secret dm" jwt=${sampleJwt}`,
    stack: oversizedFrames,
    timestamp: "2026-12-30T10:00:00Z",
    appVersion: "0.2.0",
  });
  assert.equal(breadcrumb.call_stack_symbols.length, MAX_CRASH_STACK_FRAMES);
  assert.equal(breadcrumb.truncated, true);

  const bundle = buildRedactedDiagnosticBundle({
    appVersion: "0.2.0",
    userAgent:
      "Mozilla/5.0 (Macintosh; Intel Mac OS X 14_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36",
    exportedAt: "2026-12-30T10:05:00Z",
    safeModeActive: true,
    update: {
      channel: "preview",
      autoCheckEnabled: true,
      lastCheckedAt: "2026-12-30T09:00:00Z",
      status: "error",
      latestVersion: "0.3.0",
      updateRequired: true,
      customManifestUrl: "https://private-mirror.example.invalid/manifest.json?sig=PRIVATE_SIG",
      errorMessage: "Failed https://private-mirror.example.invalid/manifest.json?sig=PRIVATE_SIG Bearer abc999",
    },
    preferences: {
      theme: "dark",
      transmitMode: "ptt",
      notifyChatMention: false,
      autoCheckEnabled: true,
      updateChannel: "preview",
      customManifestUrl: "https://private-mirror.example.invalid/manifest.json?sig=PRIVATE_SIG",
    },
    crashBreadcrumb: breadcrumb,
    entries: Array.from({ length: 120 }, (_, i) => ({
      timestamp: "2026-12-30T10:01:00Z",
      level: "error",
      category: "ui",
      message: `entry-${i} ${"x".repeat(450)} dm_body="secret_${i}" peer_id=p_${i}`,
      metadata: {
        channel_id: "ch-1",
        "mumbo.web.authSession.v1": `{"accessToken":"${sampleJwt}"}`,
        authorization: `Bearer tok_${i}`,
      },
    })),
  });

  assert.equal(DIAGNOSTIC_BUNDLE_FILENAME, "mumbo-diagnostics-redacted.json");
  assert.equal(bundle.schema_version, 1);
  assert.equal(bundle.metadata.platform, "web");
  assert.equal(bundle.metadata.user_agent_family, "chromium");
  assert.equal(bundle.metadata.coarse_platform, "macos");
  assert.equal(bundle.metadata.has_crash_breadcrumb, true);
  assert.equal(bundle.preferences.has_custom_manifest_url, true);

  const json = serializeRedactedDiagnosticBundle(bundle);
  assert.ok(new TextEncoder().encode(json).length <= MAX_DIAGNOSTIC_BUNDLE_BYTES);
  assert.doesNotThrow(() => JSON.parse(json));

  for (const forbidden of [
    sampleJwt,
    "PRIVATE_SIG",
    "private-mirror.example.invalid",
    "abc999",
    "peer_secret",
    "secret dm",
    "Chrome/131.0.0.0",
    "mumbo.web.authSession.v1",
    "tok_119",
    "secret_119",
    "p_119",
  ]) {
    assert.equal(json.includes(forbidden), false, `Bundle leaked forbidden string: ${forbidden}`);
  }
  assert.equal(doubleRedactText(json), json);
  assert.equal(coerceUserAgentFamily("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0) Safari/604.1"), "safari");
  assert.equal(coerceCoarsePlatform("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0) Safari/604.1"), "ios");
  assert.equal(coerceCoarsePlatform("Mozilla/5.0 (Linux; Android 15; Pixel) Chrome/131.0"), "android");
  assert.equal(coerceCoarsePlatform("Mozilla/5.0 (Windows NT 10.0; Win64; x64)"), "windows");
});

test("ErrorBoundary crash-state normalization and global error filtering handle edge cases safely", () => {
  assert.equal(
    classifyGlobalErrorEvent({
      message: "",
      target: { tagName: "IMG" },
      error: null,
    }),
    "ignore",
  );
  assert.equal(
    classifyGlobalErrorEvent({
      message: "ResizeObserver loop limit exceeded",
    }),
    "ignore",
  );
  assert.equal(
    classifyGlobalErrorEvent({
      message: "Script error.",
      filename: "",
      error: null,
    }),
    "ignore",
  );
  assert.equal(
    classifyGlobalErrorEvent({
      message: "TypeError: Cannot read properties of undefined",
      filename: "app.js",
      error: new TypeError("boom"),
    }),
    "fatal",
  );

  const abortErr = new Error("aborted");
  abortErr.name = "AbortError";
  assert.equal(classifyUnhandledRejection(abortErr), "ignore");
  assert.equal(classifyUnhandledRejection(new Error("unhandled")), "fatal");

  const hostile = Object.create(null) as Record<string, unknown>;
  Object.defineProperty(hostile, "message", {
    get() {
      throw new Error("getter exploded");
    },
  });
  const fatalFromHostile = createFatalErrorState("window_error", hostile, {
    timestamp: "2026-12-30T11:00:00Z",
    appVersion: "0.1.0",
  });
  assert.equal(fatalFromHostile.hasError, true);
  assert.equal(fatalFromHostile.breadcrumb.source, "window_error");
  assert.ok(fatalFromHostile.breadcrumb.message.length > 0);
});

test("resetLocalPreferences clears ONLY the 3 explicit preference keys and preserves authSession", () => {
  assert.deepEqual([...RESETTABLE_PREFERENCE_STORAGE_KEYS], [
    "mumbo.web.updatePrefs.v1",
    "mumbo.web.audioPrefs.v1",
    "mumbo.web.mention_prefs.v1",
  ]);

  const storage = new MemoryStorage();
  storage.setItem("mumbo.web.updatePrefs.v1", "{}");
  storage.setItem("mumbo.web.audioPrefs.v1", "{}");
  storage.setItem("mumbo.web.mention_prefs.v1", "{}");
  storage.setItem("mumbo.web.authSession.v1", '{"accessToken":"keep"}');
  storage.setItem("other.key", "keep");

  const removed = resetLocalPreferences(storage);
  assert.deepEqual(removed, [...RESETTABLE_PREFERENCE_STORAGE_KEYS]);
  assert.equal(storage.getItem("mumbo.web.updatePrefs.v1"), null);
  assert.equal(storage.getItem("mumbo.web.audioPrefs.v1"), null);
  assert.equal(storage.getItem("mumbo.web.mention_prefs.v1"), null);
  assert.equal(storage.getItem("mumbo.web.authSession.v1"), '{"accessToken":"keep"}');
  assert.equal(storage.getItem("other.key"), "keep");

  const throwingStorage: DiagnosticsStorageLike = {
    removeItem() {
      throw new Error("denied");
    },
  };
  assert.doesNotThrow(() => resetLocalPreferences(throwingStorage));
});

test("controller runs 4h periodic & visibility-resume staleness checks and protects mandatory prompts", async () => {
  const sample = loadSampleManifest();
  const mandatoryManifest: UpdateManifest = {
    ...sample,
    version: "0.3.0",
    min_supported_version: "0.2.0",
  };

  let fetchCount = 0;
  let currentNowMs = Date.parse("2026-12-30T00:00:00.000Z");
  let hidden = false;
  let resolveFetch: (() => void) | null = null;
  let returnMandatory = false;

  const prevDoc = (globalThis as { document?: unknown }).document;
  const listeners = new Map<string, Set<() => void>>();
  (globalThis as { document?: unknown }).document = {
    get hidden() {
      return hidden;
    },
    addEventListener(event: string, fn: () => void) {
      const set = listeners.get(event) ?? new Set<() => void>();
      set.add(fn);
      listeners.set(event, set);
    },
    removeEventListener(event: string, fn: () => void) {
      listeners.get(event)?.delete(fn);
    },
  };

  const storage = new MemoryStorage();
  const transport = new LiveKitWebVoiceTransport({
    roomFactory: makeRoomFactory(),
    qosPollIntervalMs: 0,
  });

  const controller = new MumboWebClientController({
    transport,
    storage,
    currentWebVersion: "0.1.0",
    updateNow: () => new Date(currentNowMs),
    updateCheckIntervalMs: 60,
    updateFetchImpl: async () => {
      fetchCount += 1;
      if (resolveFetch) {
        await new Promise<void>((resolve) => {
          const done = resolveFetch;
          resolveFetch = null;
          done?.();
          resolve();
        });
      }
      return makeJsonResponse(returnMandatory ? mandatoryManifest : sample);
    },
  });

  try {
    // 1. Initial check (stale) succeeds; unstarted scheduler ignores unsolicited visibilitychange.
    await controller.checkForUpdates();
    assert.equal(fetchCount, 1);

    currentNowMs += DEFAULT_AUTO_CHECK_INTERVAL_MS;
    hidden = false;
    for (const fn of listeners.get("visibilitychange") ?? []) fn();
    await new Promise((r) => setTimeout(r, 10));
    assert.equal(fetchCount, 1);
    currentNowMs -= DEFAULT_AUTO_CHECK_INTERVAL_MS;

    // Enable scheduler (mirrors mount.tsx startup).
    controller.scheduleDeferredUpdateCheck(60_000);

    // 2. Non-mandatory update while in voice stays silent on floating pill.
    const state1 = controller.getState();
    (controller as unknown as { state: typeof state1 }).state = {
      ...state1,
      connectionState: { status: "connected", room_name: "r-1" },
    };
    assert.equal(shouldRenderFloatingUpdatePrompt(controller.getState().update, true), false);

    // 3. Fresh visibility resume skips redundant fetch.
    hidden = false;
    for (const fn of listeners.get("visibilitychange") ?? []) fn();
    await Promise.resolve();
    assert.equal(fetchCount, 1);

    // 4. Stale (>= 4 h) visibility resume triggers check and surfaces mandatory prompt immediately.
    currentNowMs += DEFAULT_AUTO_CHECK_INTERVAL_MS;
    returnMandatory = true;
    for (const fn of listeners.get("visibilitychange") ?? []) fn();
    await new Promise((r) => setTimeout(r, 20));
    assert.equal(fetchCount, 2);
    assert.equal(controller.getState().update.updateRequired, true);
    assert.equal(shouldRenderFloatingUpdatePrompt(controller.getState().update, true), true);

    // 5. dismissUpdatePrompt is ignored for mandatory updates.
    controller.dismissUpdatePrompt("0.3.0");
    assert.equal(controller.getState().update.dismissedVersion, null);
    assert.equal(shouldShowUpdatePrompt(controller.getState().update), true);

    // 6. Periodic timer fires when stale, skips when disabled, and stops on dispose.
    currentNowMs += 60;
    await new Promise((r) => setTimeout(r, 90));
    assert.ok(fetchCount >= 3, `Expected periodic check to fire, got fetchCount=${fetchCount}`);

    controller.setAutoCheckForUpdates(false);
    const countAfterDisable = fetchCount;
    currentNowMs += 120;
    await new Promise((r) => setTimeout(r, 100));
    assert.equal(fetchCount, countAfterDisable);

    // 7. Re-enable does not overlap while checking.
    controller.setAutoCheckForUpdates(true);
    let releaseSlow!: () => void;
    const slowPromise = new Promise<void>((r) => {
      releaseSlow = r;
    });
    (controller as unknown as { updateFetchImpl: typeof fetch }).updateFetchImpl = async () => {
      fetchCount += 1;
      await slowPromise;
      return makeJsonResponse(mandatoryManifest);
    };
    const inflight = controller.checkForUpdates();
    const skipped = await controller.checkForUpdatesIfStale();
    assert.equal(skipped, null);
    releaseSlow();
    await inflight;

    controller.dispose();
    const countAfterDispose = fetchCount;
    currentNowMs += 200;
    await new Promise((r) => setTimeout(r, 90));
    assert.equal(fetchCount, countAfterDispose);
  } finally {
    controller.dispose();
    if (prevDoc === undefined) {
      delete (globalThis as { document?: unknown }).document;
    } else {
      (globalThis as { document?: unknown }).document = prevDoc;
    }
  }
});

test("bilingual diagnostic labels and zero-CDN / static-glass invariants hold", () => {
  const en = getDiagnosticUiLabels("en");
  const zh = getDiagnosticUiLabels("zh-Hans");
  assert.equal(en.downloadDiagnosticsButton, "Download Redacted Diagnostics");
  assert.equal(en.resetPrefsButton, "Reset Local Preferences");
  assert.equal(en.reloadAppButton, "Reload App");
  assert.equal(zh.downloadDiagnosticsButton, "下载脱敏诊断包");
  assert.equal(zh.resetPrefsButton, "重置本地偏好设置");
  assert.equal(zh.reloadAppButton, "重新加载应用");

  for (const rel of [
    "src/diagnostics.ts",
    "src/app/error-boundary-state.ts",
    "src/app/ErrorBoundary.tsx",
    "src/app/mount.tsx",
    "src/app/UpdatePromptPill.tsx",
    "src/app/PreferencesModal.tsx",
  ]) {
    const src = readFileSync(join(WEB_ROOT, rel), "utf8");
    assert.equal(src.includes("dangerouslySetInnerHTML"), false, `${rel} must not use dangerouslySetInnerHTML`);
    assert.equal(src.includes("innerHTML"), false, `${rel} must not use innerHTML`);
    assert.equal(/https?:\/\//i.test(src), false, `${rel} must remain zero-CDN`);
  }

  const boundarySrc = readFileSync(join(WEB_ROOT, "src/app/ErrorBoundary.tsx"), "utf8");
  assert.ok(boundarySrc.includes('data-glass-surface="static-chrome"'));
  assert.ok(boundarySrc.includes('data-glass-role="modal"'));
  assert.ok(boundarySrc.includes("getDerivedStateFromError"));
  assert.ok(boundarySrc.includes("componentDidCatch"));

  const cssSrc = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  assert.ok(cssSrc.includes(".recovery-card"));
  assert.ok(cssSrc.includes(".update-prompt-pill.mandatory"));
  assert.ok(cssSrc.includes(".update-mandatory-banner"));
});

test("rev-1013 regressions: escaped JSON keys, header JSON boundaries, ReDoS linearity, and truncated passthrough", () => {
  // 1. Escaped JSON keys & values must be fully redacted without breaking escaped quotes.
  const escapedPayload =
    '{\\"dm_body\\": \\"secret dm text\\", \\"peer_id\\": \\"u_secret\\", \\"token\\": \\"tok123\\", \\"cookie\\": \\"sid=secret999\\", \\"set-cookie\\": \\"sid=sc999; HttpOnly\\", \\"authorization\\": \\"Bearer tok999\\", \\"channel_id\\": \\"ch-7\\"}';
  const redactedEscaped = redactDiagnosticsText(escapedPayload);
  for (const secret of [
    "secret dm text",
    "u_secret",
    "tok123",
    "secret999",
    "sc999",
    "tok999",
  ]) {
    assert.equal(redactedEscaped.includes(secret), false, `Escaped JSON leaked: ${secret}`);
  }
  assert.equal(
    redactedEscaped,
    '{\\"dm_body\\": \\"<redacted>\\", \\"peer_id\\": \\"<redacted>\\", \\"token\\": \\"<redacted>\\", \\"cookie\\": \\"<redacted>\\", \\"set-cookie\\": \\"<redacted>\\", \\"authorization\\": \\"<redacted>\\", \\"channel_id\\": \\"ch-7\\"}',
  );
  assert.equal(doubleRedactText(redactedEscaped), redactedEscaped);

  // 2. RELATIVE_QUERY_FRAGMENT_REGEX must remain linear on long slash runs (no quadratic ReDoS).
  const hostilePath = `${"/".repeat(20_000)}!`;
  const startMs = performance.now();
  const outPath = redactDiagnosticsText(hostilePath);
  const elapsedMs = performance.now() - startMs;
  assert.equal(outPath, hostilePath);
  assert.ok(elapsedMs < 50, `Expected linear redaction (< 50ms), took ${elapsedMs.toFixed(2)}ms`);

  // 3. Serialized JSON containing Set-Cookie / Cookie / Authorization headers must preserve valid JSON & idempotency.
  const headerMessages = [
    "Set-Cookie: sid=s999; Expires=Wed, 01 Jan 2027 00:00:00 GMT; HttpOnly",
    "Cookie: session=abc123; csrf=xyz789",
    "Authorization: Bearer tok_header_secret",
    '{"set-cookie": "sid=nested999; HttpOnly", "channel_id": "ch-9"}',
  ];
  for (const msg of headerMessages) {
    const serialized = JSON.stringify({ message: msg, channel_id: "ch-1" });
    const once = redactDiagnosticsText(serialized);
    const twice = doubleRedactText(once);
    assert.equal(twice, once, `Not idempotent for header JSON: ${msg}`);
    const parsed = JSON.parse(once) as { message: string; channel_id: string };
    assert.equal(parsed.channel_id, "ch-1");
    assert.equal(parsed.message.includes("s999"), false);
    assert.equal(parsed.message.includes("abc123"), false);
    assert.equal(parsed.message.includes("xyz789"), false);
    assert.equal(parsed.message.includes("tok_header_secret"), false);
    assert.equal(parsed.message.includes("nested999"), false);
  }

  // Also verify already-redacted header placeholders inside compact JSON survive untouched.
  const compactRedacted = [
    '{"message":"Set-Cookie: <redacted>","channel_id":"ch-1"}',
    '{"message":"Cookie: <redacted>","channel_id":"ch-1"}',
    '{"message":"Authorization: <redacted>","channel_id":"ch-1"}',
  ];
  for (const sample of compactRedacted) {
    assert.equal(doubleRedactText(sample), sample);
    assert.deepEqual(JSON.parse(doubleRedactText(sample)), JSON.parse(sample));
  }

  // 4. buildRedactedDiagnosticBundle preserves crashBreadcrumb.truncated === true.
  const truncatedBreadcrumb = normalizeCrashBreadcrumb({
    source: "error_boundary",
    name: "OverflowError",
    message: "Too many frames",
    stack: Array.from({ length: 20 }, (_, i) => `at fn${i} (app.js:${i}:1)`),
    timestamp: "2026-12-30T12:00:00Z",
    appVersion: "0.2.0",
  });
  assert.equal(truncatedBreadcrumb.call_stack_symbols.length, MAX_CRASH_STACK_FRAMES);
  assert.equal(truncatedBreadcrumb.truncated, true);
  const bundle = buildRedactedDiagnosticBundle({
    appVersion: "0.2.0",
    crashBreadcrumb: truncatedBreadcrumb,
  });
  assert.equal(bundle.crash_breadcrumb?.truncated, true);
});

test("rev-1013r2 regressions: quoted/unclosed headers, embedded quotes/backslashes, Digest/Cookie commas, and JSON round-trip", () => {
  const bareCases: Array<{ raw: string; forbidden: string[] }> = [
    { raw: 'Set-Cookie: "sid=s999"', forbidden: ["s999"] },
    { raw: "Set-Cookie: 'sid=s999'", forbidden: ["s999"] },
    { raw: 'Set-Cookie: \\"sid=s999\\"', forbidden: ["s999"] },
    { raw: 'Cookie: "sid=c999', forbidden: ["c999"] },
    { raw: 'Set-Cookie: sid="s999"; HttpOnly', forbidden: ["s999"] },
    { raw: "Set-Cookie: sid=abc\\def; HttpOnly", forbidden: ["abc", "def"] },
    { raw: 'Authorization: Bearer "tok999"', forbidden: ["tok999"] },
    {
      raw: 'Authorization: Digest username="alice", response="secret123"',
      forbidden: ["alice", "secret123"],
    },
    {
      raw: "Cookie: session=abc,def; csrf=xyz789",
      forbidden: ["abc", "def", "xyz789"],
    },
  ];
  for (const { raw, forbidden } of bareCases) {
    const once = redactDiagnosticsText(raw);
    for (const secret of forbidden) {
      assert.equal(once.includes(secret), false, `Header "${raw}" leaked "${secret}" -> "${once}"`);
    }
    assert.ok(once.includes(REDACTED_VALUE), `Expected <redacted> in "${once}"`);
    assert.equal(doubleRedactText(once), once, `Not idempotent for "${raw}" -> "${once}"`);
  }

  // JSON-embedded Set-Cookie with quoted value must keep JSON valid and leak nothing.
  const embeddedJson = '{"message":"Set-Cookie: \\"sid=s999\\"; HttpOnly","channel_id":"ch-1"}';
  const redactedEmbedded = redactDiagnosticsText(embeddedJson);
  assert.equal(redactedEmbedded.includes("s999"), false, `Leaked s999 in ${redactedEmbedded}`);
  assert.equal(doubleRedactText(redactedEmbedded), redactedEmbedded);
  assert.deepEqual(JSON.parse(redactedEmbedded), {
    message: "Set-Cookie: <redacted>",
    channel_id: "ch-1",
  });

  // Escaped-JSON-embedded header preserves outer escaped JSON quotes and subsequent fields.
  const escapedEmbedded =
    '{\\"message\\":\\"Set-Cookie: sid=s999; HttpOnly\\",\\"channel_id\\":\\"ch-2\\"}';
  const redactedEscapedEmbedded = redactDiagnosticsText(escapedEmbedded);
  assert.equal(
    redactedEscapedEmbedded,
    '{\\"message\\":\\"Set-Cookie: <redacted>\\",\\"channel_id\\":\\"ch-2\\"}',
  );
  assert.equal(doubleRedactText(redactedEscapedEmbedded), redactedEscapedEmbedded);

  // Nested escaped JSON header inside outer JSON string preserves inner delimiters & channel_id.
  const nestedJson = JSON.stringify({
    message: '{"note":"Set-Cookie: sid=nested999; HttpOnly","channel_id":"ch-9"}',
    channel_id: "ch-1",
  });
  const redactedNested = redactDiagnosticsText(nestedJson);
  assert.equal(redactedNested.includes("nested999"), false, `Leaked nested999 in ${redactedNested}`);
  assert.equal(doubleRedactText(redactedNested), redactedNested);
  const parsedNested = JSON.parse(redactedNested) as { message: string; channel_id: string };
  assert.equal(parsedNested.channel_id, "ch-1");
  assert.deepEqual(JSON.parse(parsedNested.message), {
    note: "Set-Cookie: <redacted>",
    channel_id: "ch-9",
  });

  // Linear performance check on repeated bare headers.
  const manyHeaders = Array.from({ length: 2_000 }, (_, i) => `Set-Cookie: sid=v${i}; HttpOnly`).join("\n");
  const t0 = performance.now();
  const manyRedacted = redactDiagnosticsText(manyHeaders);
  const elapsedMs = performance.now() - t0;
  assert.equal(manyRedacted.includes("v1999"), false);
  assert.ok(elapsedMs < 100, `Expected linear bare-header scan (< 100ms), took ${elapsedMs.toFixed(2)}ms`);

  // Multiline header followed by non-secret diagnostic field preserves channel_id.
  const multi = "Set-Cookie: sid=s999; Expires=Wed, 01 Jan 2027 00:00:00 GMT; HttpOnly\nchannel_id=ch-7";
  assert.equal(redactDiagnosticsText(multi), "Set-Cookie: <redacted>\nchannel_id=ch-7");

  // Escaped newline inside JSON string preserves following field.
  const jsonMulti = JSON.stringify({
    message: "Set-Cookie: sid=s999; HttpOnly\nchannel_id=ch-7",
    channel_id: "ch-1",
  });
  const parsedMulti = JSON.parse(redactDiagnosticsText(jsonMulti)) as {
    message: string;
    channel_id: string;
  };
  assert.deepEqual(parsedMulti, {
    message: "Set-Cookie: <redacted>\nchannel_id=ch-7",
    channel_id: "ch-1",
  });
});

test("rev-1013r3 regressions: 3-layer JSON/escaped-JSON pipeline, escaped newlines, apostrophes, braces, unclosed quotes, and ReDoS", () => {
  // 1. Escaped \n / \r / \t headers and keys (JSON.stringify and bare literal forms).
  const escapedNewlineCases: Array<{ raw: string; forbidden: string[]; keep?: string[] }> = [
    {
      raw: JSON.stringify({ message: "error\nSet-Cookie: sid=s999; HttpOnly", channel_id: "ch-1" }),
      forbidden: ["s999"],
      keep: ["ch-1"],
    },
    { raw: "error\\rSet-Cookie: sid=s999; HttpOnly", forbidden: ["s999"] },
    { raw: "error\\tSet-Cookie: sid=s999; HttpOnly", forbidden: ["s999"] },
    { raw: "error\\nCookie: sid=c999; csrf=x999", forbidden: ["c999", "x999"] },
    {
      raw: 'error\\nAuthorization: Digest username="alice", response="secret123"',
      forbidden: ["alice", "secret123"],
    },
    {
      raw: "Cookie: a=111; b=222\\nSet-Cookie: c=333; HttpOnly\\nchannel_id=ch-5",
      forbidden: ["111", "222", "333"],
      keep: ["channel_id=ch-5"],
    },
    {
      raw: JSON.stringify({
        message: "Cookie: a=111; b=222\nSet-Cookie: c=333; HttpOnly\nchannel_id=ch-5",
        channel_id: "ch-1",
      }),
      forbidden: ["111", "222", "333"],
      keep: ["channel_id=ch-5", "ch-1"],
    },
    { raw: 'error\\n"set-cookie": "sid=s999"', forbidden: ["s999"] },
    { raw: "error\\ntoken=tok999", forbidden: ["tok999"] },
    { raw: "error\\ntoken: tok999", forbidden: ["tok999"] },
  ];
  for (const { raw, forbidden, keep } of escapedNewlineCases) {
    const once = redactDiagnosticsText(raw);
    for (const secret of forbidden) {
      assert.equal(once.includes(secret), false, `Escaped newline leaked "${secret}" in ${once}`);
    }
    for (const item of keep ?? []) {
      assert.ok(once.includes(item), `Expected "${item}" preserved in ${once}`);
    }
    assert.equal(doubleRedactText(once), once, `Not idempotent: ${once}`);
  }
  // Even backslash before `n` must NOT trigger a fake newline boundary.
  assert.equal(redactDiagnosticsText("foo\\\\ntoken=keep_safe"), "foo\\\\ntoken=keep_safe");

  // 2. Inline English apostrophes must not poison header redaction.
  const apostropheCases: Array<{ raw: string; forbidden: string[] }> = [
    { raw: "can't auth: Cookie: sid='s999' csrf=xyz789", forbidden: ["s999", "xyz789"] },
    {
      raw: "user's request failed: Authorization: Bearer tok'999_secret",
      forbidden: ["tok'999_secret", "999_secret"],
    },
    {
      raw: "user's token failed; Authorization: Digest realm='x', response='secret123'",
      forbidden: ["secret123"],
    },
    { raw: "can't authenticate; Set-Cookie: sid='s999'; HttpOnly", forbidden: ["s999"] },
  ];
  for (const { raw, forbidden } of apostropheCases) {
    const once = redactDiagnosticsText(raw);
    for (const secret of forbidden) {
      assert.equal(once.includes(secret), false, `Apostrophe case leaked "${secret}" in ${once}`);
    }
    assert.equal(doubleRedactText(once), once, `Not idempotent: ${once}`);
  }

  // 3. Unclosed/orphan quotes and double-serialized JSON.
  const orphanCases: Array<{ raw: string; forbidden: string[]; keep?: string[] }> = [
    {
      raw: 'Failed on "header Authorization: Digest username="alice", response="secret123"',
      forbidden: ["alice", "secret123"],
    },
    {
      raw: JSON.stringify({
        message: 'Saw "Set-Cookie: sid="s999"; HttpOnly" channel_id=ch-7',
        channel_id: "ch-1",
      }),
      forbidden: ["s999"],
      keep: ["ch-1"],
    },
    {
      raw: JSON.stringify({
        message: 'Error "bad Authorization: Digest username="alice", response="secret123""',
        channel_id: "ch-1",
      }),
      forbidden: ["alice", "secret123"],
      keep: ["ch-1"],
    },
    {
      raw: 'foo \\" Authorization: Digest username=\\"alice\\", response=\\"secret123\\"',
      forbidden: ["alice", "secret123"],
    },
  ];
  for (const { raw, forbidden, keep } of orphanCases) {
    const once = redactDiagnosticsText(raw);
    for (const secret of forbidden) {
      assert.equal(once.includes(secret), false, `Orphan quote leaked "${secret}" in ${once}`);
    }
    for (const item of keep ?? []) {
      assert.ok(once.includes(item), `Expected "${item}" preserved in ${once}`);
    }
    assert.equal(doubleRedactText(once), once, `Not idempotent: ${once}`);
  }

  const doubleJsonHeaders = [
    'Set-Cookie: "sid=s999"',
    'Cookie: "sid=c999',
    'Set-Cookie: sid="s999"; HttpOnly',
    'Authorization: Bearer "tok999"',
    'Authorization: Digest username="alice", response="secret123"',
    'Set-Cookie: sid="s999"\\',
    '{"note":"Set-Cookie: sid=nested999; HttpOnly","channel_id":"ch-9"}',
  ];
  for (const innerMessage of doubleJsonHeaders) {
    const doubleSerialized = JSON.stringify({
      message: JSON.stringify({ message: innerMessage, channel_id: "ch-1" }),
      channel_id: "outer-1",
    });
    const once = redactDiagnosticsText(doubleSerialized);
    assert.equal(doubleRedactText(once), once, `Double JSON not idempotent: ${innerMessage}`);
    for (const secret of ["s999", "c999", "tok999", "alice", "secret123", "nested999"]) {
      assert.equal(once.includes(secret), false, `Double JSON leaked "${secret}" in ${once}`);
    }
    const outer = JSON.parse(once) as { message: string; channel_id: string };
    assert.equal(outer.channel_id, "outer-1");
    const inner = JSON.parse(outer.message) as { message: string; channel_id: string };
    assert.equal(inner.channel_id, "ch-1");
    if (innerMessage.startsWith('{"note"')) {
      assert.deepEqual(JSON.parse(inner.message), {
        note: "Set-Cookie: <redacted>",
        channel_id: "ch-9",
      });
    }
  }

  const escapedInnerBackslash =
    '{\\"msg\\":\\"a\\\\\\",\\"b\\":\\"Set-Cookie: sid=s999; HttpOnly\\",\\"channel_id\\":\\"ch-2\\"}';
  const redactedInnerBs = redactDiagnosticsText(escapedInnerBackslash);
  assert.equal(redactedInnerBs.includes("s999"), false, `Leaked s999 in ${redactedInnerBs}`);
  assert.ok(redactedInnerBs.includes('\\"msg\\":\\"a\\\\\\"'), `Lost msg in ${redactedInnerBs}`);
  assert.ok(
    redactedInnerBs.includes('\\"channel_id\\":\\"ch-2\\"'),
    `Lost channel_id in ${redactedInnerBs}`,
  );
  assert.equal(doubleRedactText(redactedInnerBs), redactedInnerBs);

  // 4. Relative brace depth tracking.
  const braceCases: Array<{ raw: string; forbidden: string[]; keep?: string[] }> = [
    { raw: "Request { Set-Cookie: sid={s999}tail; HttpOnly", forbidden: ["s999", "tail"] },
    { raw: "ctx { Authorization: Bearer {tok}secret123", forbidden: ["tok", "secret123"] },
    {
      raw: "req { Authorization: Bearer a{b}c; sig=secret123\nchannel_id=ch-1",
      forbidden: ["secret123"],
      keep: ["channel_id=ch-1"],
    },
    {
      raw: "Request { Set-Cookie: sid={s999}tail; HttpOnly } channel_id=ch-1",
      forbidden: ["s999", "tail"],
      keep: ["channel_id=ch-1"],
    },
  ];
  for (const { raw, forbidden, keep } of braceCases) {
    const once = redactDiagnosticsText(raw);
    for (const secret of forbidden) {
      assert.equal(once.includes(secret), false, `Brace case leaked "${secret}" in ${once}`);
    }
    for (const item of keep ?? []) {
      assert.ok(once.includes(item), `Expected "${item}" preserved in ${once}`);
    }
    assert.equal(doubleRedactText(once), once, `Not idempotent: ${once}`);
  }

  // 5. Unclosed quoted keys/values, double-escaped keys, cross-line header separator, depth safety, and ReDoS.
  const unclosedCases: Array<{ raw: string; forbidden: string[] }> = [
    { raw: '{"cookie": "sid=c999', forbidden: ["c999"] },
    { raw: '{"set-cookie": "sid=s999', forbidden: ["s999"] },
    { raw: "{'cookie': 'sid=c999", forbidden: ["c999"] },
    { raw: '{\\"cookie\\": \\"sid=c999', forbidden: ["c999"] },
    { raw: '{\\\\\\"set-cookie\\\\\\": \\\\\\"sid=nested999; HttpOnly\\\\\\"}', forbidden: ["nested999"] },
    { raw: 'token="tok999', forbidden: ["tok999"] },
    { raw: 'dm_body="secret_dm', forbidden: ["secret_dm"] },
    { raw: '{"dm_body": "secret_dm', forbidden: ["secret_dm"] },
  ];
  for (const { raw, forbidden } of unclosedCases) {
    const once = redactDiagnosticsText(raw);
    for (const secret of forbidden) {
      assert.equal(once.includes(secret), false, `Unclosed case leaked "${secret}" in ${once}`);
    }
    assert.equal(doubleRedactText(once), once, `Not idempotent: ${once}`);
  }

  assert.equal(
    redactDiagnosticsText("Cookie:\nSet-Cookie: sid=s999; HttpOnly"),
    "Cookie:\nSet-Cookie: <redacted>",
  );

  // Depth safety and ReDoS linearity checks (< 50ms each).
  const perfVectors = [
    `${"[".repeat(5_000)}${"]".repeat(5_000)}`,
    `${"/".repeat(20_000)}!`,
    `${"\\".repeat(50_000)}ntoken=x`,
    "\\n".repeat(25_000),
    `{"cookie":"${"a".repeat(30_000)}`,
  ];
  for (const vec of perfVectors) {
    const t0 = performance.now();
    assert.doesNotThrow(() => redactDiagnosticsText(vec));
    const elapsedMs = performance.now() - t0;
    assert.ok(elapsedMs < 50, `Expected < 50ms for vector len=${vec.length}, took ${elapsedMs.toFixed(2)}ms`);
  }
});

test("rev-1013r4 regressions: triple-escaped keys, truncated escaped values, root JSON strings, Bearer/Basic word boundaries, and 50k ReDoS", () => {
  // 1. Triple-escaped keys in truncated, prefixed, and escaped-newline contexts.
  const tripleCases: Array<{ raw: string; forbidden: string[]; keep?: string[] }> = [
    { raw: String.raw`{\\\"cookie\\\": \\\"sid=c999`, forbidden: ["c999"] },
    { raw: String.raw`{\\\"set-cookie\\\": \\\"sid=s999`, forbidden: ["s999"] },
    { raw: String.raw`{\\\"token\\\": \\\"tok999`, forbidden: ["tok999"] },
    { raw: String.raw`{\\\"dm_body\\\": \\\"secret_dm`, forbidden: ["secret_dm"] },
    { raw: String.raw`prefix {\\\"set-cookie\\\": \\\"sid=s999; HttpOnly\\\"}`, forbidden: ["s999"] },
    {
      raw: String.raw`{\\\"set-cookie\\\": \\\"sid=s999; HttpOnly\\\", \\\"channel_id\\\": \\\"ch-1\\\"`,
      forbidden: ["s999"],
      keep: ["ch-1"],
    },
    { raw: String.raw`error\n\\\"set-cookie\\\": \\\"sid=s999; HttpOnly\\\"`, forbidden: ["s999"] },
    { raw: String.raw`error\n\\\"dm_body\\\": \\\"secret_dm\\\"`, forbidden: ["secret_dm"] },
    { raw: String.raw`token=\\\"a\\\\\"b999\\\"`, forbidden: ["b999"] },
  ];
  for (const { raw, forbidden, keep } of tripleCases) {
    const once = redactDiagnosticsText(raw);
    for (const secret of forbidden) {
      assert.equal(once.includes(secret), false, `Triple case leaked "${secret}" in ${once}`);
    }
    for (const item of keep ?? []) {
      assert.ok(once.includes(item), `Expected "${item}" preserved in ${once}`);
    }
    assert.equal(doubleRedactText(once), once, `Not idempotent: ${once}`);
  }

  // 2. Truncated/malformed escaped values must not stop at an isolated backslash.
  const malformedEscaped: Array<{ raw: string; forbidden: string[]; keep?: string[] }> = [
    {
      raw: '{"message":"{\\"set-cookie\\": \\"sid=fzzddd","channel_id":"ch-1"',
      forbidden: ["fzzddd"],
      keep: ["ch-1"],
    },
    { raw: String.raw`\"token\": \"a\\"b999\"`, forbidden: ["b999"] },
  ];
  for (const { raw, forbidden, keep } of malformedEscaped) {
    const once = redactDiagnosticsText(raw);
    for (const secret of forbidden) {
      assert.equal(once.includes(secret), false, `Malformed escaped leaked "${secret}" in ${once}`);
    }
    for (const item of keep ?? []) {
      assert.ok(once.includes(item), `Expected "${item}" preserved in ${once}`);
    }
    assert.equal(doubleRedactText(once), once, `Not idempotent: ${once}`);
  }

  // 3. Root-level JSON-wrapped and prefixed double-serialized JSON strings.
  const rootDouble1 = JSON.stringify(JSON.stringify({ "set-cookie": "sid=fzzccc" }));
  const rootRedacted1 = redactDiagnosticsText(rootDouble1);
  assert.equal(rootRedacted1.includes("fzzccc"), false, `Leaked fzzccc in ${rootRedacted1}`);
  assert.deepEqual(JSON.parse(JSON.parse(rootRedacted1) as string), { "set-cookie": "<redacted>" });
  assert.equal(doubleRedactText(rootRedacted1), rootRedacted1);

  const prefixedDouble = `ERR ${rootDouble1}`;
  const prefixedRedacted = redactDiagnosticsText(prefixedDouble);
  assert.equal(prefixedRedacted.includes("fzzccc"), false, `Leaked fzzccc in ${prefixedRedacted}`);
  assert.equal(doubleRedactText(prefixedRedacted), prefixedRedacted);

  const rootDouble2 = JSON.stringify(
    JSON.stringify({ message: "err\nSet-Cookie: sid=fzz777; HttpOnly", channel_id: "ch-1" }),
  );
  const rootRedacted2 = redactDiagnosticsText(rootDouble2);
  assert.equal(rootRedacted2.includes("fzz777"), false, `Leaked fzz777 in ${rootRedacted2}`);
  assert.deepEqual(JSON.parse(JSON.parse(rootRedacted2) as string), {
    message: "err\nSet-Cookie: <redacted>",
    channel_id: "ch-1",
  });
  assert.equal(doubleRedactText(rootRedacted2), rootRedacted2);

  // 4. Bearer/Basic word boundaries (hyphen & newline allowed; identifier & even-backslash skipped).
  const authCases: Array<{ raw: string; forbidden: string[] }> = [
    { raw: "x-Bearer tok999", forbidden: ["tok999"] },
    { raw: "x-Basic dXNlcjpwYXNz", forbidden: ["dXNlcjpwYXNz"] },
    { raw: "Bearer\ntok999", forbidden: ["tok999"] },
    { raw: "Basic\ndXNlcjpwYXNz", forbidden: ["dXNlcjpwYXNz"] },
    { raw: "error\\nBearer tok999", forbidden: ["tok999"] },
  ];
  for (const { raw, forbidden } of authCases) {
    const once = redactDiagnosticsText(raw);
    for (const secret of forbidden) {
      assert.equal(once.includes(secret), false, `Auth boundary leaked "${secret}" in ${once}`);
    }
    assert.equal(doubleRedactText(once), once, `Not idempotent: ${once}`);
  }
  assert.equal(redactDiagnosticsText("myBearer tok999"), "myBearer tok999");
  assert.equal(redactDiagnosticsText("foo\\\\nBearer keep_safe"), "foo\\\\nBearer keep_safe");

  // 5. 50k backslash ReDoS checks (< 50ms each).
  const bsPerfVectors = [
    `${String.raw`token=\\\"`}${"\\".repeat(50_000)}!`,
    `${String.raw`token=\"`}${"\\".repeat(50_000)}!`,
  ];
  for (const vec of bsPerfVectors) {
    const t0 = performance.now();
    assert.doesNotThrow(() => redactDiagnosticsText(vec));
    const elapsedMs = performance.now() - t0;
    assert.ok(elapsedMs < 50, `Expected < 50ms for len=${vec.length}, took ${elapsedMs.toFixed(2)}ms`);
  }
});
