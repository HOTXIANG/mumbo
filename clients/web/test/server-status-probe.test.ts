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
  PRECONNECT_RECOVERY_STATUS_COOLDOWN_MS,
  PRECONNECT_STATUS_DEBOUNCE_MS,
  PRECONNECT_STATUS_POLL_INTERVAL_MS,
  PRECONNECT_STATUS_RATE_LIMIT_BACKOFF_MS,
  SERVER_RTT_POLL_INTERVAL_MS,
  SERVER_RTT_PROBE_TIMEOUT_MS,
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
    visibilityState: "visible" as DocumentVisibilityState,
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
      doc.visibilityState = next ? "hidden" : "visible";
      for (const listener of listeners.get("visibilitychange") ?? []) {
        listener();
      }
    },
    setVisibilityState(next: DocumentVisibilityState) {
      doc.visibilityState = next;
      doc.hidden = next === "hidden";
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

    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 1);
    assert.equal(controller.getState().preconnectStatus?.rateLimited, true);
    assert.equal(controller.getState().preconnectStatus?.failed, true);

    // Next 30s tick stays inside the 60s default backoff window (no extra /api/v1/status call).
    t.mock.timers.tick(PRECONNECT_STATUS_POLL_INTERVAL_MS);
    await waitFor(
      () => requests.filter((r) => r.url.endsWith("/healthz")).length >= 1,
      "healthz tick fired during backoff",
    );
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 1);

    // After backoff expires at t = 60s, automatic /api/v1/status polling resumes cleanly.
    mode = "ok";
    t.mock.timers.tick(PRECONNECT_STATUS_RATE_LIMIT_BACKOFF_MS - PRECONNECT_STATUS_POLL_INTERVAL_MS);
    await waitFor(
      () =>
        requests.filter((r) => r.url.endsWith("/api/v1/status")).length === 2 &&
        controller.getState().preconnectStatus?.probing === false &&
        controller.getState().preconnectStatus?.rateLimited === false,
      "post-backoff probe settled",
    );
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 2);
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
      return new Response(
        new ReadableStream({
          start() {
            // Keep SSE stream open cleanly so reconnect timers do not emit unrelated state updates.
          },
        }),
        { status: 200, headers: { "Content-Type": "text/event-stream" } },
      );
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

    // 30s foreground tick triggers silent periodic refresh without spinner flicker while keeping cached data.
    holdNext = true;
    t.mock.timers.tick(PRECONNECT_STATUS_POLL_INTERVAL_MS);
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 2);
    assert.equal(controller.getState().preconnectStatus?.probing, false);
    assert.equal(controller.getState().preconnectStatus?.activeUsers, 2);

    // Hiding the document aborts in-flight probe and stops both polling loops.
    fakeDoc.setHidden(true);
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status"))[1].signal?.aborted, true);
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

test("MumboAPIClient.probeHealthz sends unauthenticated no-store GET /healthz", async () => {
  const abort = new AbortController();
  const { fetchImpl, requests } = recordFetch(() => makeJsonResponse({ status: "ok" }));
  const client = new MumboAPIClient("https://demo.example.org///", fetchImpl);

  const res = await client.probeHealthz(abort.signal);
  assert.deepEqual(res, { status: "ok" });
  assert.equal(requests.length, 1);
  assert.equal(requests[0].method, "GET");
  assert.equal(requests[0].url, "https://demo.example.org/healthz");
  assert.equal(requests[0].cache, "no-store");
  assert.equal(requests[0].credentials, "omit");
  assert.equal(requests[0].headers.get("cache-control"), "no-store");
  assert.equal(requests[0].headers.get("accept"), "application/json");
  assert.equal(requests[0].headers.get("authorization"), null);
  assert.equal(requests[0].signal, abort.signal);
});

test("Welcome Hub runs serial wait-after-complete 1s /healthz ticks preserving cached counts with zero spinner flicker", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval", "Date"] });

  const prevDocument = (globalThis as { document?: unknown }).document;
  const fakeDoc = makeFakeDocument();
  Object.defineProperty(globalThis, "document", {
    value: fakeDoc,
    configurable: true,
    writable: true,
  });

  let fakeNow = 10_000;
  let nextHealthDeltaMs = 0;
  let lastHealthJsonConsumed: Promise<void> = Promise.resolve();
  const healthzHolder: { resolve: ((res: Response) => void) | null } = { resolve: null };
  let holdHealthz = false;
  const { fetchImpl, requests } = recordFetch((req) => {
    if (req.url.endsWith("/api/v1/status")) {
      return makeJsonResponse(statusPayload({ active_users: 8, max_users: 64 }));
    }
    if (req.url.endsWith("/healthz")) {
      if (holdHealthz) {
        return new Promise<Response>((resolve) => {
          healthzHolder.resolve = resolve;
        });
      }
      fakeNow += nextHealthDeltaMs;
      const tracked = makeTrackedJsonResponse({ status: "ok" });
      lastHealthJsonConsumed = tracked.jsonConsumed;
      return tracked.response;
    }
    throw new Error(`unexpected URL: ${req.url}`);
  });

  const { transport } = makeTransport();
  const controller = new MumboWebClientController({
    transport,
    fetchImpl,
    nowMs: () => fakeNow,
  });
  const probingStatesSeen: boolean[] = [];
  controller.subscribe((s) => {
    if (s.preconnectStatus) {
      probingStatesSeen.push(s.preconnectStatus.probing);
    }
  });

  try {
    controller.setServerUrl("https://demo.example.org");
    controller.startPreconnectStatusPolling();
    // Duplicate start + non-canonical URL edit must not issue duplicate requests.
    controller.startPreconnectStatusPolling({ immediate: false });
    controller.setServerUrl("HTTPS://DEMO.EXAMPLE.ORG:443/");

    await waitFor(
      () =>
        controller.getState().preconnectStatus?.probing === false &&
        controller.getState().preconnectStatus?.activeUsers === 8,
      "initial status settled",
    );
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 1);
    assert.equal(requests.filter((r) => r.url.endsWith("/healthz")).length, 0);
    probingStatesSeen.length = 0;

    // Hold the first 1s /healthz request in flight across multiple seconds: no overlapping request.
    holdHealthz = true;
    fakeNow += SERVER_RTT_POLL_INTERVAL_MS;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    await waitFor(
      () => requests.filter((r) => r.url.endsWith("/healthz")).length === 1,
      "first healthz sent",
    );
    const firstHealthReq = requests.filter((r) => r.url.endsWith("/healthz"))[0];
    assert.equal(firstHealthReq.cache, "no-store");
    assert.equal(firstHealthReq.credentials, "omit");
    assert.equal(firstHealthReq.headers.get("cache-control"), "no-store");
    assert.equal(firstHealthReq.headers.get("authorization"), null);

    // Advance 2s (< 2.5s timeout): still only 1 in-flight /healthz request (wait-after-complete).
    fakeNow += 2_000;
    t.mock.timers.tick(2_000);
    await nextImmediate();
    assert.equal(requests.filter((r) => r.url.endsWith("/healthz")).length, 1);

    // Resolve first /healthz after 2012ms latency delta: preserves cached 8/64 and never sets probing: true.
    fakeNow += 12;
    healthzHolder.resolve?.(makeJsonResponse({ status: "ok" }));
    await waitFor(() => controller.getState().preconnectStatus?.rttMs === 2012, "first healthz settled");
    assert.equal(controller.getState().preconnectStatus?.activeUsers, 8);
    assert.equal(controller.getState().preconnectStatus?.maxUsers, 64);
    assert.equal(controller.getState().preconnectStatus?.failed, false);
    assert.equal(probingStatesSeen.includes(true), false);

    // Next 1s tick fires only AFTER completion (999ms -> no request; +1ms -> 2nd /healthz).
    holdHealthz = false;
    nextHealthDeltaMs = 14;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS - 1);
    await nextImmediate();
    assert.equal(requests.filter((r) => r.url.endsWith("/healthz")).length, 1);
    fakeNow += 1;
    t.mock.timers.tick(1);
    await waitFor(
      () =>
        requests.filter((r) => r.url.endsWith("/healthz")).length === 2 &&
        controller.getState().preconnectStatus?.rttMs === 14,
      "second healthz settled",
    );
    await lastHealthJsonConsumed;
    await nextImmediate();
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 1);
    assert.equal(controller.getState().preconnectStatus?.activeUsers, 8);
    assert.equal(controller.getState().preconnectStatus?.maxUsers, 64);
    assert.equal(probingStatesSeen.includes(true), false);

    // Bounded AbortController timeout (2.5s) transitions to Offline and schedules next 1s tick.
    holdHealthz = true;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    await waitFor(
      () => requests.filter((r) => r.url.endsWith("/healthz")).length === 3,
      "third healthz sent",
    );
    const timedOutReq = requests.filter((r) => r.url.endsWith("/healthz"))[2];
    assert.equal(timedOutReq.signal?.aborted, false);
    fakeNow += SERVER_RTT_PROBE_TIMEOUT_MS;
    t.mock.timers.tick(SERVER_RTT_PROBE_TIMEOUT_MS);
    await waitFor(
      () => controller.getState().preconnectStatus?.failed === true,
      "timeout marks offline",
    );
    assert.equal(timedOutReq.signal?.aborted, true);
    assert.equal(controller.getState().preconnectStatus?.activeUsers, null);
    assert.equal(controller.getState().preconnectStatus?.maxUsers, null);

    // Explicit manual Refresh shows spinner even when prior failed state exists.
    holdHealthz = false;
    const manualPromise = controller.refreshPreconnectStatus({ force: true });
    assert.equal(controller.getState().preconnectStatus?.probing, true);
    await manualPromise;
    assert.equal(controller.getState().preconnectStatus?.probing, false);
    assert.equal(controller.getState().preconnectStatus?.failed, false);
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

test("Welcome Hub offline->online recovery enforces >=5s cooldown and respects 429 backoff", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval", "Date"] });

  const prevDocument = (globalThis as { document?: unknown }).document;
  const fakeDoc = makeFakeDocument();
  Object.defineProperty(globalThis, "document", {
    value: fakeDoc,
    configurable: true,
    writable: true,
  });

  let fakeNow = 50_000;
  let statusBehavior: "ok" | "500" | "429" = "500";
  let healthzBehavior: "ok" | "500" = "ok";
  let activeUsers = 3;
  let lastHealthJsonConsumed: Promise<void> = Promise.resolve();
  let lastStatusJsonConsumed: Promise<void> = Promise.resolve();
  const { fetchImpl, requests } = recordFetch((req) => {
    if (req.url.endsWith("/api/v1/status")) {
      if (statusBehavior === "500") {
        const tracked = makeTrackedJsonResponse({ error: { code: "err", message: "down" } }, 500);
        lastStatusJsonConsumed = tracked.jsonConsumed;
        return tracked.response;
      }
      if (statusBehavior === "429") {
        const tracked = makeTrackedJsonResponse(
          { error: { code: "rate_limited", message: "slow" } },
          429,
          { "Retry-After": "30" },
        );
        lastStatusJsonConsumed = tracked.jsonConsumed;
        return tracked.response;
      }
      const tracked = makeTrackedJsonResponse(
        statusPayload({ active_users: activeUsers, max_users: 16 }),
      );
      lastStatusJsonConsumed = tracked.jsonConsumed;
      return tracked.response;
    }
    if (req.url.endsWith("/healthz")) {
      if (healthzBehavior === "500") {
        const tracked = makeTrackedJsonResponse({ error: { code: "err", message: "down" } }, 500);
        lastHealthJsonConsumed = tracked.jsonConsumed;
        return tracked.response;
      }
      const tracked = makeTrackedJsonResponse({ status: "ok" });
      lastHealthJsonConsumed = tracked.jsonConsumed;
      return tracked.response;
    }
    throw new Error(`unexpected URL: ${req.url}`);
  });

  const { transport } = makeTransport();
  const controller = new MumboWebClientController({
    transport,
    fetchImpl,
    nowMs: () => fakeNow,
  });

  try {
    controller.setServerUrl("https://flaky.example.org");
    controller.startPreconnectStatusPolling();
    await waitFor(
      () => controller.getState().preconnectStatus?.failed === true,
      "initial status failure",
    );
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 1);

    // 1st recovery at +1s: /healthz succeeds -> triggers silent /api/v1/status refresh immediately.
    statusBehavior = "ok";
    activeUsers = 5;
    fakeNow += SERVER_RTT_POLL_INTERVAL_MS;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    await waitFor(
      () =>
        requests.filter((r) => r.url.endsWith("/api/v1/status")).length === 2 &&
        controller.getState().preconnectStatus?.activeUsers === 5,
      "first recovery status refresh",
    );
    await lastHealthJsonConsumed;
    await lastStatusJsonConsumed;
    await nextImmediate();
    assert.equal(controller.getState().preconnectStatus?.probing, false);

    // Flap down at +2s, recover again at +3s (only 2s after last recovery < 5s cooldown): suppressed & deferred.
    healthzBehavior = "500";
    fakeNow += SERVER_RTT_POLL_INTERVAL_MS;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    await waitFor(() => controller.getState().preconnectStatus?.failed === true, "flapped down");
    await lastHealthJsonConsumed;
    await nextImmediate();

    healthzBehavior = "ok";
    activeUsers = 9;
    fakeNow += SERVER_RTT_POLL_INTERVAL_MS;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    await waitFor(
      () =>
        requests.filter((r) => r.url.endsWith("/healthz")).length === 3 &&
        controller.getState().preconnectStatus?.failed === false,
      "recovered inside cooldown",
    );
    await lastHealthJsonConsumed;
    await nextImmediate();
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 2);

    // Advance until 5s cooldown expires (3s more -> total 5s since first recovery): deferred refresh fires.
    for (let i = 0; i < 3; i += 1) {
      const targetHealthCount = 4 + i;
      fakeNow += SERVER_RTT_POLL_INTERVAL_MS;
      t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
      await waitFor(
        () => requests.filter((r) => r.url.endsWith("/healthz")).length === targetHealthCount,
        `health tick ${targetHealthCount}`,
      );
      await lastHealthJsonConsumed;
      await nextImmediate();
    }
    assert.ok(PRECONNECT_RECOVERY_STATUS_COOLDOWN_MS >= 5_000);
    await waitFor(
      () =>
        requests.filter((r) => r.url.endsWith("/api/v1/status")).length === 3 &&
        controller.getState().preconnectStatus?.activeUsers === 9,
      "deferred recovery status refresh fired after cooldown",
    );

    // Active 429 backoff blocks recovery /api/v1/status refresh even when /healthz returns 200 OK.
    statusBehavior = "429";
    await controller.refreshPreconnectStatus({ force: true });
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 4);
    assert.equal(controller.getState().preconnectStatus?.rateLimited, true);
    assert.equal(controller.getState().preconnectStatus?.failed, true);

    fakeNow += PRECONNECT_RECOVERY_STATUS_COOLDOWN_MS + SERVER_RTT_POLL_INTERVAL_MS;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    await waitFor(
      () => requests.filter((r) => r.url.endsWith("/healthz")).length >= 7,
      "healthz runs during 429 backoff",
    );
    assert.equal(requests.filter((r) => r.url.endsWith("/api/v1/status")).length, 4);
    assert.equal(controller.getState().preconnectStatus?.rateLimited, true);
    assert.equal(controller.getState().preconnectStatus?.failed, true);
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

test("in-channel 1s /healthz RTT updates emit only via subscribeServerRtt with zero top-level notifications, pause on hidden, and guard disconnect/switch", async (t) => {
  t.mock.timers.enable({ apis: ["setTimeout", "setInterval", "Date"] });

  const prevDocument = (globalThis as { document?: unknown }).document;
  const fakeDoc = makeFakeDocument();
  Object.defineProperty(globalThis, "document", {
    value: fakeDoc,
    configurable: true,
    writable: true,
  });

  let fakeNow = 100_000;
  let nextHealthDeltaMs = 15;
  let holdHealthz = false;
  const heldHealthHolder: { resolve: ((res: Response) => void) | null } = { resolve: null };
  const { fetchImpl, requests } = recordFetch((req) => {
    if (req.url.endsWith("/healthz")) {
      if (holdHealthz) {
        return new Promise<Response>((resolve) => {
          heldHealthHolder.resolve = resolve;
        });
      }
      fakeNow += nextHealthDeltaMs;
      return makeJsonResponse({ status: "ok" });
    }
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
      return new Response(
        new ReadableStream({
          start() {
            // Keep SSE stream open cleanly so reconnect timers do not emit unrelated state updates.
          },
        }),
        { status: 200, headers: { "Content-Type": "text/event-stream" } },
      );
    }
    if (req.url.endsWith("/api/v1/status")) {
      return makeJsonResponse(statusPayload({ active_users: 1, max_users: 8 }));
    }
    throw new Error(`unexpected URL: ${req.url}`);
  });

  const { transport } = makeTransport();
  const controller = new MumboWebClientController({
    transport,
    fetchImpl,
    nowMs: () => fakeNow,
  });

  try {
    assert.equal(await controller.connectToServer("https://one.example.org"), true);
    assert.equal(controller.getState().serverRttMs, 15);
    assert.equal(requests.filter((r) => r.url.endsWith("/healthz")).length, 1);
    for (const toast of controller.getState().toasts) {
      controller.dismissToast(toast.id);
    }
    await waitFor(
      () => controller.getState().eventStreamState === "open",
      "initial SSE stream open",
    );

    let topLevelUpdates = 0;
    const rttUpdates: Array<number | null> = [];
    let prevTopState = controller.getState();
    const unsubTop = controller.subscribe((nextState) => {
      if (nextState !== prevTopState) {
        topLevelUpdates += 1;
        prevTopState = nextState;
      }
    });
    const unsubRtt = controller.subscribeServerRtt((rtt) => {
      rttUpdates.push(rtt);
    });
    const baseTop = topLevelUpdates;
    rttUpdates.length = 0;

    // 1st in-channel tick at +1s (23ms) and 2nd at +2s (41ms) — zero top-level notifications.
    nextHealthDeltaMs = 23;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    await waitFor(() => controller.getState().serverRttMs === 23, "in-channel rtt 23ms");
    const pollReq = requests.filter((r) => r.url.endsWith("/healthz"))[1];
    assert.equal(pollReq.cache, "no-store");
    assert.equal(pollReq.credentials, "omit");
    assert.equal(pollReq.headers.get("cache-control"), "no-store");
    assert.equal(pollReq.headers.get("authorization"), null);

    nextHealthDeltaMs = 41;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    await waitFor(() => controller.getState().serverRttMs === 41, "in-channel rtt 41ms");
    assert.deepEqual(rttUpdates, [23, 41]);
    assert.equal(topLevelUpdates - baseTop, 0);

    // Timeout during in-channel poll emits null ONLY via subscribeServerRtt and schedules next tick.
    holdHealthz = true;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    await waitFor(
      () => requests.filter((r) => r.url.endsWith("/healthz")).length === 4,
      "in-channel timeout probe sent",
    );
    t.mock.timers.tick(SERVER_RTT_PROBE_TIMEOUT_MS);
    await waitFor(() => controller.getState().serverRttMs === null, "in-channel timeout clears rtt");
    assert.deepEqual(rttUpdates, [23, 41, null]);
    assert.equal(topLevelUpdates - baseTop, 0);
    holdHealthz = false;

    // Pause immediately when tab becomes hidden (visibilityState="hidden"), resume immediately when visible.
    fakeDoc.setVisibilityState("hidden");
    const hiddenHealthCount = requests.filter((r) => r.url.endsWith("/healthz")).length;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS * 5);
    assert.equal(requests.filter((r) => r.url.endsWith("/healthz")).length, hiddenHealthCount);

    nextHealthDeltaMs = 19;
    fakeDoc.setVisibilityState("visible");
    await waitFor(() => controller.getState().serverRttMs === 19, "resume visible rtt 19ms");
    assert.equal(requests.filter((r) => r.url.endsWith("/healthz")).length, hiddenHealthCount + 1);
    assert.equal(topLevelUpdates - baseTop, 0);

    // Generation guard on server switch: stale in-flight /healthz is aborted and ignored.
    holdHealthz = true;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    const staleReqCount = requests.filter((r) => r.url.endsWith("/healthz")).length;
    const staleReq = requests.filter((r) => r.url.endsWith("/healthz"))[staleReqCount - 1];
    assert.equal(staleReq.signal?.aborted, false);
    const staleResolve = heldHealthHolder.resolve;
    holdHealthz = false;
    nextHealthDeltaMs = 11;
    assert.equal(await controller.connectToServer("https://two.example.org"), true);
    assert.equal(staleReq.signal?.aborted, true);
    assert.equal(controller.getState().serverRttMs, 11);

    const staleSwitchResp = makeTrackedJsonResponse({ status: "ok" });
    staleResolve?.(staleSwitchResp.response);
    await staleSwitchResp.jsonConsumed;
    await nextImmediate();
    assert.equal(controller.getState().serverRttMs, 11);

    // Generation guard on disconnectServer: stops loop and clears RTT.
    holdHealthz = true;
    t.mock.timers.tick(SERVER_RTT_POLL_INTERVAL_MS);
    const preDisconnectHealthCount = requests.filter((r) => r.url.endsWith("/healthz")).length;
    const preDisconnectReq = requests.filter((r) => r.url.endsWith("/healthz"))[preDisconnectHealthCount - 1];
    const preDisconnectResolve = heldHealthHolder.resolve;
    await controller.disconnectServer();
    assert.equal(preDisconnectReq.signal?.aborted, true);
    assert.equal(controller.getState().serverRttMs, null);
    const staleDisconnectResp = makeTrackedJsonResponse({ status: "ok" });
    preDisconnectResolve?.(staleDisconnectResp.response);
    await staleDisconnectResp.jsonConsumed;
    await nextImmediate();
    assert.equal(controller.getState().serverRttMs, null);

    unsubTop();
    unsubRtt();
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

test("App, WelcomeView, and PreferencesModal isolate 1 Hz RTT updates without CDN URLs", () => {
  const appSrc = readFileSync(join(WEB_ROOT, "src/app/App.tsx"), "utf8");
  assert.match(appSrc, /function ServerRttBadge\(/);
  assert.match(appSrc, /<ServerRttBadge\s+subscribeServerRtt=\{handleSubscribeServerRtt\}\s+initialRttMs=\{state\.serverRttMs\}/);
  assert.match(appSrc, /subscribeServerRtt=\{handleSubscribeServerRtt\}/);
  assert.equal(/https?:\/\//i.test(appSrc), false, "App.tsx must remain zero-CDN");

  const prefsSrc = readFileSync(join(WEB_ROOT, "src/app/PreferencesModal.tsx"), "utf8");
  assert.match(prefsSrc, /function LiveControlRttValue\(/);
  assert.match(prefsSrc, /subscribeServerRtt\?: \(listener: \(rttMs: number \| null\) => void\) => \(\) => void;/);
  assert.equal(/https?:\/\//i.test(prefsSrc), false, "PreferencesModal.tsx must remain zero-CDN");

  const welcomeSrc = readFileSync(join(WEB_ROOT, "src/app/WelcomeView.tsx"), "utf8");
  assert.match(welcomeSrc, /statusLayoutKey/);
  assert.match(welcomeSrc, /showInitialChecking/);
  assert.doesNotMatch(welcomeSrc, /deps:\s*\[[^\]]*state\.preconnectStatus/);
});
