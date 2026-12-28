import assert from "node:assert/strict";
import { existsSync, readFileSync } from "node:fs";
import { dirname, join } from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import {
  LiveKitWebVoiceTransport,
  MumboAPIClient,
  MumboAPIError,
} from "../src/index.ts";
import type {
  LiveKitEventHandler,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  PublicStatusResponse,
} from "../src/index.ts";
import {
  MumboWebClientController,
  PRECONNECT_STATUS_DEBOUNCE_MS,
  PRECONNECT_STATUS_POLL_INTERVAL_MS,
  PRECONNECT_STATUS_RATE_LIMIT_BACKOFF_MS,
} from "../src/app/client-controller.ts";
import {
  formatServerUserCountAriaLabel,
  formatServerUserCountLabel,
  isServerCapacityFull,
  normalizePreconnectServerUrl,
} from "../src/app/state.ts";

const TEST_DIR = dirname(fileURLToPath(import.meta.url));
const WEB_ROOT = join(TEST_DIR, "..");

interface RecordedRequest {
  url: string;
  method: string;
  headers: Headers;
  cache: RequestCache | undefined;
  credentials: RequestCredentials | undefined;
  signal: AbortSignal | null | undefined;
}

class FakeRoom implements LiveKitRoomLike {
  isRecording = false;
  connectCalls = 0;
  setMicrophoneEnabledCalls = 0;
  localParticipant = {
    identity: "guest",
    setMicrophoneEnabled: async () => {
      this.setMicrophoneEnabledCalls += 1;
    },
  };
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();
  async connect(): Promise<void> {
    this.connectCalls += 1;
  }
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

function nextImmediate(): Promise<void> {
  return new Promise((resolve) => setImmediate(resolve));
}

async function waitFor(predicate: () => boolean, label: string, maxTurns = 200): Promise<void> {
  for (let i = 0; i < maxTurns; i += 1) {
    if (predicate()) return;
    await nextImmediate();
  }
  throw new Error(`Timed out waiting for condition: ${label}`);
}

function makeTrackedJsonResponse(
  body: unknown,
  status = 200,
  headers: Record<string, string> = {},
): { response: Response; jsonConsumed: Promise<void> } {
  const response = makeJsonResponse(body, status, headers);
  const origJson = response.json.bind(response);
  let markConsumed: () => void = () => undefined;
  const jsonConsumed = new Promise<void>((resolve) => {
    markConsumed = resolve;
  });
  response.json = async () => {
    try {
      return await origJson();
    } finally {
      markConsumed();
    }
  };
  return { response, jsonConsumed };
}

function makeJsonResponse(body: unknown, status = 200, headers: Record<string, string> = {}): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json", ...headers },
  });
}

function makeFakeDocument() {
  const listeners = new Map<string, Set<() => void>>();
  const doc = {
    hidden: false,
    addEventListener(type: string, listener: () => void) {
      const set = listeners.get(type) ?? new Set<() => void>();
      set.add(listener);
      listeners.set(type, set);
    },
    removeEventListener(type: string, listener: () => void) {
      listeners.get(type)?.delete(listener);
    },
    setHidden(next: boolean) {
      doc.hidden = next;
      for (const listener of listeners.get("visibilitychange") ?? []) {
        listener();
      }
    },
    listenerCount(type: string): number {
      return listeners.get(type)?.size ?? 0;
    },
  };
  return doc;
}

function makeTransport() {
  let prepareCalls = 0;
  const room = new FakeRoom();
  const roomFactory: LiveKitRoomFactory = {
    createRoom: () => room,
  };
  const transport = new LiveKitWebVoiceTransport({
    roomFactory,
    qosPollIntervalMs: 0,
  });
  transport.prepareConnection = async () => {
    prepareCalls += 1;
  };
  return {
    transport,
    room,
    getPrepareCalls: () => prepareCalls,
  };
}

function recordFetch(
  handler: (req: RecordedRequest, index: number) => Response | Promise<Response>,
): { fetchImpl: typeof fetch; requests: RecordedRequest[] } {
  const requests: RecordedRequest[] = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    const rec: RecordedRequest = {
      url: String(input),
      method: init?.method ?? "GET",
      headers: new Headers(init?.headers),
      cache: init?.cache,
      credentials: init?.credentials,
      signal: init?.signal,
    };
    requests.push(rec);
    return handler(rec, requests.length - 1);
  };
  return { fetchImpl, requests };
}

function statusPayload(overrides: Partial<PublicStatusResponse> = {}): PublicStatusResponse {
  return {
    status: "ok",
    version: "0.1.0",
    channel_count: 3,
    allow_anonymous: true,
    server_time: "2026-12-28T09:00:00Z",
    ...overrides,
  };
}

test("MumboAPIClient.getPublicStatus sends unauthenticated no-store GET /api/v1/status", async () => {
  const abort = new AbortController();
  const { fetchImpl, requests } = recordFetch(() =>
    makeJsonResponse(statusPayload({ active_users: 0, max_users: 0 })),
  );
  const client = new MumboAPIClient("https://demo.example.org///", fetchImpl);

  const res = await client.getPublicStatus(abort.signal);
  assert.equal(res.status, "ok");
  assert.equal(res.active_users, 0);
  assert.equal(res.max_users, 0);
  assert.equal(requests.length, 1);
  assert.equal(requests[0].method, "GET");
  assert.equal(requests[0].url, "https://demo.example.org/api/v1/status");
  assert.equal(requests[0].cache, "no-store");
  assert.equal(requests[0].credentials, "omit");
  assert.equal(requests[0].headers.get("cache-control"), "no-store");
  assert.equal(requests[0].headers.get("accept"), "application/json");
  assert.equal(requests[0].headers.get("authorization"), null);
  assert.equal(requests[0].signal, abort.signal);
});

test("MumboAPIClient.getPublicStatus preserves omitted/null active_users and full capacity", async () => {
  const omittedFetch = recordFetch(() => makeJsonResponse(statusPayload()));
  const omittedRes = await new MumboAPIClient("https://private.example.invalid", omittedFetch.fetchImpl).getPublicStatus();
  assert.equal("active_users" in omittedRes, false);
  assert.equal(formatServerUserCountLabel(omittedRes.active_users, omittedRes.max_users), null);

  const nullFetch = recordFetch(() =>
    makeJsonResponse(statusPayload({ active_users: null, max_users: 16 })),
  );
  const nullRes = await new MumboAPIClient("https://private.example.invalid", nullFetch.fetchImpl).getPublicStatus();
  assert.equal(nullRes.active_users, null);
  assert.equal(formatServerUserCountLabel(nullRes.active_users, nullRes.max_users), null);

  const fullFetch = recordFetch(() =>
    makeJsonResponse(statusPayload({ active_users: 4, max_users: 4 })),
  );
  const fullRes = await new MumboAPIClient("https://full.example.invalid", fullFetch.fetchImpl).getPublicStatus();
  assert.equal(formatServerUserCountLabel(fullRes.active_users, fullRes.max_users), "4/4");
  assert.equal(isServerCapacityFull(fullRes.active_users, fullRes.max_users), true);
});

test("MumboAPIClient.getPublicStatus falls back to GET /healthz strictly on HTTP 404 with counts omitted", async () => {
  const abort = new AbortController();
  const { fetchImpl, requests } = recordFetch((req) => {
    if (req.url.endsWith("/api/v1/status")) {
      return makeJsonResponse({ error: { code: "not_found", message: "missing" } }, 404);
    }
    if (req.url.endsWith("/healthz")) {
      return makeJsonResponse({ status: "ok" }, 200);
    }
    throw new Error(`unexpected URL: ${req.url}`);
  });
  const client = new MumboAPIClient("https://legacy.example.invalid", fetchImpl);

  const res = await client.getPublicStatus(abort.signal);
  assert.deepEqual(res, {
    status: "ok",
    version: "",
    channel_count: 0,
    allow_anonymous: true,
    server_time: "",
  });
  assert.equal("active_users" in res, false);
  assert.equal("max_users" in res, false);
  assert.equal(requests.length, 2);
  assert.equal(requests[0].url, "https://legacy.example.invalid/api/v1/status");
  assert.equal(requests[1].url, "https://legacy.example.invalid/healthz");
  assert.equal(requests[1].cache, "no-store");
  assert.equal(requests[1].credentials, "omit");
  assert.equal(requests[1].headers.get("cache-control"), "no-store");
  assert.equal(requests[1].headers.get("authorization"), null);
  assert.equal(requests[1].signal, abort.signal);
});

test("MumboAPIClient.getPublicStatus propagates HTTP 429 and non-404 errors without fallback or retry", async () => {
  for (const status of [401, 403, 429, 500]) {
    const headers: Record<string, string> = status === 429 ? { "Retry-After": "45" } : {};
    const { fetchImpl, requests } = recordFetch(() =>
      makeJsonResponse({ error: { code: `err_${status}`, message: `http ${status}` } }, status, headers),
    );
    const client = new MumboAPIClient("https://demo.example.org", fetchImpl);

    await assert.rejects(
      () => client.getPublicStatus(),
      (err: unknown) => {
        assert.ok(err instanceof MumboAPIError);
        assert.equal(err.status, status);
        if (status === 429) {
          assert.equal(err.retryAfterSeconds, 45);
        } else {
          assert.equal(err.retryAfterSeconds, undefined);
        }
        return true;
      },
    );
    assert.equal(requests.length, 1);
  }
});

test("pure status formatting, capacity, and URL normalization helpers", () => {
  assert.equal(formatServerUserCountLabel(null, null), null);
  assert.equal(formatServerUserCountLabel(undefined, 64), null);
  assert.equal(formatServerUserCountLabel(Number.NaN, 64), null);
  assert.equal(formatServerUserCountLabel(0, null), "0");
  assert.equal(formatServerUserCountLabel(0, undefined), "0");
  assert.equal(formatServerUserCountLabel(0, 0), "0");
  assert.equal(formatServerUserCountLabel(0, 64), "0/64");
  assert.equal(formatServerUserCountLabel(8, 0), "8");
  assert.equal(formatServerUserCountLabel(8, -1), "8");
  assert.equal(formatServerUserCountLabel(1, 0.5), "1");
  assert.equal(formatServerUserCountLabel(4, 4), "4/4");

  assert.equal(formatServerUserCountAriaLabel(null, 64), null);
  assert.equal(formatServerUserCountAriaLabel(0, 0), "0 online");
  assert.equal(formatServerUserCountAriaLabel(1, null), "1 online");
  assert.equal(formatServerUserCountAriaLabel(1, 0.5), "1 online");
  assert.equal(formatServerUserCountAriaLabel(0, 64), "0 of 64 online");
  assert.equal(formatServerUserCountAriaLabel(64, 64), "64 of 64 online");

  assert.equal(isServerCapacityFull(null, 4), false);
  assert.equal(isServerCapacityFull(4, null), false);
  assert.equal(isServerCapacityFull(4, 0), false);
  assert.equal(isServerCapacityFull(4, -5), false);
  assert.equal(isServerCapacityFull(3, 4), false);
  assert.equal(isServerCapacityFull(4, 4), true);
  assert.equal(isServerCapacityFull(5, 4), true);

  assert.equal(
    normalizePreconnectServerUrl("HTTPS://Demo.Example.ORG:443/sub/?token=abc#frag"),
    "https://demo.example.org/sub",
  );
  assert.equal(normalizePreconnectServerUrl("http://demo.example.org:80/"), "http://demo.example.org");
  assert.equal(normalizePreconnectServerUrl("http://demo.example.org:8080/mumbo/"), "http://demo.example.org:8080/mumbo");
  assert.equal(normalizePreconnectServerUrl("ftp://demo.example.org"), null);
  assert.equal(normalizePreconnectServerUrl("https://user:pass@demo.example.org"), null);
  assert.equal(normalizePreconnectServerUrl("not a url"), null);
  assert.equal(normalizePreconnectServerUrl("   "), null);
});

test("controller debounces setServerUrl, guards stale out-of-order responses, and avoids auth/mic/transport", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval", "Date"] });

  const resolvers: Array<(res: Response) => void> = [];
  const { fetchImpl, requests } = recordFetch(
    () =>
      new Promise<Response>((resolve) => {
        resolvers.push(resolve);
      }),
  );
  const { transport, room, getPrepareCalls } = makeTransport();
  const controller = new MumboWebClientController({ transport, fetchImpl });

  try {
    controller.setServerUrl("https://one.example.org");
    t.mock.timers.tick(100);
    controller.setServerUrl("https://two.example.org");
    t.mock.timers.tick(PRECONNECT_STATUS_DEBOUNCE_MS - 1);
    assert.equal(requests.length, 0);

    t.mock.timers.tick(1);
    assert.equal(requests.length, 1);
    assert.equal(requests[0].url, "https://two.example.org/api/v1/status");
    assert.equal(requests[0].headers.get("authorization"), null);
    assert.equal(controller.getState().preconnectStatus?.probing, true);

    // Start a newer probe for a different URL before the first finishes.
    controller.setServerUrl("https://three.example.org");
    assert.equal(requests[0].signal?.aborted, true);
    assert.equal(controller.getState().preconnectStatus, null);

    t.mock.timers.tick(PRECONNECT_STATUS_DEBOUNCE_MS);
    assert.equal(requests.length, 2);
    assert.equal(requests[1].url, "https://three.example.org/api/v1/status");

    // Resolve newer probe first, then resolve stale first probe out of order.
    resolvers[1](makeJsonResponse(statusPayload({ active_users: 7, max_users: 16 })));
    await waitFor(
      () =>
        controller.getState().preconnectStatus?.url === "https://three.example.org" &&
        controller.getState().preconnectStatus?.probing === false,
      "newer probe settled",
    );
    assert.equal(controller.getState().preconnectStatus?.url, "https://three.example.org");
    assert.equal(controller.getState().preconnectStatus?.activeUsers, 7);
    assert.equal(controller.getState().preconnectStatus?.maxUsers, 16);
    assert.equal(controller.getState().preconnectStatus?.probing, false);

    const stale = makeTrackedJsonResponse(statusPayload({ active_users: 99, max_users: 100 }));
    resolvers[0](stale.response);
    await stale.jsonConsumed;
    await nextImmediate();
    await nextImmediate();
    assert.equal(controller.getState().preconnectStatus?.url, "https://three.example.org");
    assert.equal(controller.getState().preconnectStatus?.activeUsers, 7);

    // Invalid URL clears state and triggers zero probes.
    controller.setServerUrl("ftp://invalid.example.org");
    t.mock.timers.tick(PRECONNECT_STATUS_DEBOUNCE_MS * 2);
    assert.equal(controller.getState().preconnectStatus, null);
    assert.equal(requests.length, 2);

    // Zero transport/token/mic touch during pre-connect probes.
    assert.equal(getPrepareCalls(), 0);
    assert.equal(room.connectCalls, 0);
    assert.equal(room.setMicrophoneEnabledCalls, 0);
    assert.equal(controller.getState().localMicPreview.status, "idle");
    assert.equal(requests.some((r) => r.url.includes("/token")), false);
  } finally {
    controller.dispose();
  }
});

test("controller respects 429 backoff without tight retry loops and resets backoff on URL change", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval", "Date"] });

  let mode: "429" | "ok" = "429";
  const { fetchImpl, requests } = recordFetch(() => {
    if (mode === "429") {
      return makeJsonResponse({ error: { code: "rate_limited", message: "slow down" } }, 429);
    }
    return makeJsonResponse(statusPayload({ active_users: 0, max_users: 10 }));
  });
  const { transport } = makeTransport();
  const controller = new MumboWebClientController({ transport, fetchImpl });

  try {
    controller.setServerUrl("https://busy.example.org");
    controller.startPreconnectStatusPolling();
    await waitFor(
      () => controller.getState().preconnectStatus?.probing === false,
      "initial 429 probe settled",
    );

    assert.equal(requests.length, 1);
    assert.equal(controller.getState().preconnectStatus?.rateLimited, true);
    assert.equal(controller.getState().preconnectStatus?.failed, true);

    // Next 30s tick stays inside the 60s default backoff window.
    t.mock.timers.tick(PRECONNECT_STATUS_POLL_INTERVAL_MS);
    await nextImmediate();
    await nextImmediate();
    assert.equal(requests.length, 1);

    // After backoff expires at t = 60s, automatic polling resumes cleanly.
    mode = "ok";
    t.mock.timers.tick(PRECONNECT_STATUS_RATE_LIMIT_BACKOFF_MS - PRECONNECT_STATUS_POLL_INTERVAL_MS);
    await waitFor(
      () =>
        requests.length === 2 &&
        controller.getState().preconnectStatus?.probing === false &&
        controller.getState().preconnectStatus?.rateLimited === false,
      "post-backoff probe settled",
    );
    assert.equal(requests.length, 2);
    assert.equal(controller.getState().preconnectStatus?.rateLimited, false);
    assert.equal(controller.getState().preconnectStatus?.failed, false);
    assert.equal(controller.getState().preconnectStatus?.activeUsers, 0);
    assert.equal(controller.getState().preconnectStatus?.maxUsers, 10);

    // Switching to another canonical URL clears any backoff from the prior host.
    mode = "429";
    await controller.refreshPreconnectStatus({ force: true });
    assert.equal(controller.getState().preconnectStatus?.rateLimited, true);
    mode = "ok";
    controller.setServerUrl("https://other.example.org");
    t.mock.timers.tick(PRECONNECT_STATUS_DEBOUNCE_MS);
    await waitFor(
      () =>
        controller.getState().preconnectStatus?.url === "https://other.example.org" &&
        controller.getState().preconnectStatus?.probing === false,
      "other host probe settled",
    );
    assert.equal(controller.getState().preconnectStatus?.url, "https://other.example.org");
    assert.equal(controller.getState().preconnectStatus?.rateLimited, false);
  } finally {
    controller.dispose();
  }
});

test("controller polls every 30s while visible and disconnected, pauses on document.hidden, aborts on connect/dispose", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval", "Date"] });

  const prevDocument = (globalThis as { document?: unknown }).document;
  const fakeDoc = makeFakeDocument();
  Object.defineProperty(globalThis, "document", {
    value: fakeDoc,
    configurable: true,
    writable: true,
  });

  const pending: { resolve: ((res: Response) => void) | null } = { resolve: null };
  let holdNext = false;
  let nextActiveUsers = 2;
  const { fetchImpl, requests } = recordFetch((req) => {
    if (req.url.endsWith("/api/v1/status")) {
      if (holdNext) {
        holdNext = false;
        return new Promise<Response>((resolve) => {
          pending.resolve = resolve;
        });
      }
      return makeJsonResponse(statusPayload({ active_users: nextActiveUsers, max_users: 8 }));
    }
    if (req.url.endsWith("/healthz")) return makeJsonResponse({ status: "ok" });
    if (req.url.endsWith("/api/v1/server")) {
      return makeJsonResponse({
        name: "Demo",
        version: "0.1.0",
        protocol_version: "1",
        root_channel_id: "root",
        channel_count: 1,
      });
    }
    if (req.url.endsWith("/api/v1/channels")) return makeJsonResponse({ channels: [] });
    if (req.url.endsWith("/api/v1/presence")) return makeJsonResponse({ participants: [] });
    if (req.url.endsWith("/api/v1/events")) {
      return new Response("", { status: 200, headers: { "Content-Type": "text/event-stream" } });
    }
    throw new Error(`unexpected URL: ${req.url}`);
  });
  const { transport } = makeTransport();
  const controller = new MumboWebClientController({ transport, fetchImpl });

  try {
    assert.equal(fakeDoc.listenerCount("visibilitychange"), 1);
    controller.setServerUrl("https://demo.example.org");
    controller.startPreconnectStatusPolling();
    await waitFor(
      () =>
        controller.getState().preconnectStatus?.probing === false &&
        controller.getState().preconnectStatus?.activeUsers === 2,
      "initial visible probe settled",
    );
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 1);

    // 30s foreground tick triggers periodic refresh while keeping cached data during probing.
    holdNext = true;
    t.mock.timers.tick(PRECONNECT_STATUS_POLL_INTERVAL_MS);
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 2);
    assert.equal(controller.getState().preconnectStatus?.probing, true);
    assert.equal(controller.getState().preconnectStatus?.activeUsers, 2);

    // Hiding the document aborts in-flight probe and stops the 30s interval.
    fakeDoc.setHidden(true);
    assert.equal(requests[1].signal?.aborted, true);
    t.mock.timers.tick(PRECONNECT_STATUS_POLL_INTERVAL_MS * 3);
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 2);
    const hiddenStale = makeTrackedJsonResponse(statusPayload({ active_users: 9, max_users: 8 }));
    pending.resolve?.(hiddenStale.response);
    await hiddenStale.jsonConsumed;
    await nextImmediate();
    await nextImmediate();
    assert.equal(controller.getState().preconnectStatus?.activeUsers, 2);

    // Returning to visible after >30s triggers an immediate stale refresh and resumes polling.
    nextActiveUsers = 5;
    fakeDoc.setHidden(false);
    await waitFor(
      () =>
        requests.filter((r) => r.url.endsWith("/api/v1/status")).length === 3 &&
        controller.getState().preconnectStatus?.probing === false &&
        controller.getState().preconnectStatus?.activeUsers === 5,
      "resume-visible probe settled",
    );
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 3);
    assert.equal(controller.getState().preconnectStatus?.activeUsers, 5);

    // connectToServer immediately aborts any in-flight status probe and stops polling.
    holdNext = true;
    void controller.refreshPreconnectStatus();
    const probeReq = requests.filter((r) => r.url.endsWith("/api/v1/status"))[3];
    assert.equal(probeReq.signal?.aborted, false);
    const connectPromise = controller.connectToServer("https://demo.example.org");
    assert.equal(probeReq.signal?.aborted, true);
    assert.equal(await connectPromise, true);
    t.mock.timers.tick(PRECONNECT_STATUS_POLL_INTERVAL_MS * 2);
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 4);

    // Disconnecting clears preconnectStatus and resumes 30s interval when visible.
    await controller.disconnectServer();
    assert.equal(controller.getState().preconnectStatus, null);
    t.mock.timers.tick(PRECONNECT_STATUS_POLL_INTERVAL_MS);
    await waitFor(
      () =>
        requests.filter((r) => r.url.endsWith("/api/v1/status")).length === 5 &&
        controller.getState().preconnectStatus?.probing === false,
      "post-disconnect probe settled",
    );
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 5);

    // dispose() removes visibilitychange listener, stops interval, and aborts in-flight probe.
    holdNext = true;
    void controller.refreshPreconnectStatus();
    const lastProbe = requests.filter((r) => r.url.endsWith("/api/v1/status"))[5];
    controller.dispose();
    assert.equal(lastProbe.signal?.aborted, true);
    assert.equal(fakeDoc.listenerCount("visibilitychange"), 0);
    t.mock.timers.tick(PRECONNECT_STATUS_POLL_INTERVAL_MS * 2);
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 6);
  } finally {
    controller.dispose();
    if (prevDocument === undefined) {
      delete (globalThis as { document?: unknown }).document;
    } else {
      Object.defineProperty(globalThis, "document", {
        value: prevDocument,
        configurable: true,
        writable: true,
      });
    }
  }
});

test("WelcomeView and theme.css match Apple benchmark without duplicate api.ts or blur shaders", () => {
  assert.equal(existsSync(join(WEB_ROOT, "src/api.ts")), false);

  const welcomeSrc = readFileSync(join(WEB_ROOT, "src/app/WelcomeView.tsx"), "utf8");
  assert.match(welcomeSrc, /IconUsers/);
  assert.match(welcomeSrc, /IconRefresh/);
  assert.match(welcomeSrc, /formatServerUserCountLabel/);
  assert.match(welcomeSrc, /isServerCapacityFull/);
  assert.match(welcomeSrc, /server-users-full/);
  assert.match(welcomeSrc, /aria-label="Refresh server status"/);
  assert.doesNotMatch(
    welcomeSrc.replace('placeholder="http://127.0.0.1:8080"', ""),
    /https?:\/\//i,
  );

  const themeSrc = readFileSync(join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  assert.match(themeSrc, /\.welcome-status-row\s*\{/);
  assert.match(themeSrc, /\.server-users-pill\s*\{[^}]*font-variant-numeric:\s*tabular-nums;/);
  const pillBlock = themeSrc.match(/\.server-users-pill\s*\{([^}]*)\}/)?.[1] ?? "";
  assert.doesNotMatch(pillBlock, /backdrop-filter/);
  assert.match(themeSrc, /\.server-users-pill\.server-users-full\s*\{[^}]*#ff3b30/i);
  assert.match(themeSrc, /\[data-theme="dark"\]\s+\.server-users-pill\.server-users-full\s*\{[^}]*#ff453a/i);
  assert.match(themeSrc, /\.welcome-refresh-btn\s*\{/);
  assert.doesNotMatch(themeSrc, /https?:\/\//i);
});
