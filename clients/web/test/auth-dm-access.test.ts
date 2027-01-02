import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import {
  DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE,
  DIRECT_MESSAGE_SIGN_IN_REQUIRED_REASON,
  LiveKitWebVoiceTransport,
  MumboAPIClient,
  MumboAPIError,
  isDirectMessageAccountRequiredError,
  mapAccountAuthErrorMessage,
  redactSecretsFromError,
  validateAuthRegistrationPassword,
  validateAuthUsername,
} from "../src/index.ts";
import type {
  AuthSessionResponse,
  LiveKitEventHandler,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  ServerInfo,
} from "../src/index.ts";
import { MumboWebClientController } from "../src/app/client-controller.ts";
import {
  AUTH_TOKEN_REFRESH_LEEWAY_MS,
  SESSION_AUTH_STORAGE_KEY,
  WEB_SESSION_MEMORY_NOTICE,
  buildAccountAuthRequest,
  buildAccountSummary,
  canSubmitAccountAuthForm,
  clearPersistedAuthSession,
  effectiveLocalIdentityFromState,
  getAvailableAccountAuthModes,
  getDefaultAccountAuthMode,
  isAuthTokenExpiringSoon,
  isSignedInToAccount,
  loadPersistedAuthSession,
  preferredDisplayLabel,
  preferredHandle,
  resolveEffectiveLocalIdentity,
  savePersistedAuthSession,
  shouldShowGuestDirectMessageBanner,
  stripSecretsForExport,
} from "../src/app/state.ts";
import type { ServerBookmarkProfile, StorageLike } from "../src/app/state.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const WEB_ROOT = path.resolve(__dirname, "..");

class SpyStorage implements StorageLike {
  readonly data = new Map<string, string>();
  readonly writes: Array<{ key: string; value: string }> = [];
  readonly removals: string[] = [];
  getItem(key: string): string | null {
    return this.data.get(key) ?? null;
  }
  setItem(key: string, value: string): void {
    this.writes.push({ key, value });
    this.data.set(key, value);
  }
  removeItem(key: string): void {
    this.removals.push(key);
    this.data.delete(key);
  }
}

class FakeRoom implements LiveKitRoomLike {
  isRecording = false;
  connectCalls: Array<{ url: string; token: string }> = [];
  disconnectCount = 0;
  sentTexts: Array<{ text: string; topic: string }> = [];
  localParticipant = {
    identity: "guest-1",
    setMicrophoneEnabled: async () => undefined,
    sendText: async (text: string, options?: { topic?: string }) => {
      this.sentTexts.push({ text, topic: options?.topic ?? "" });
    },
  };
  private readonly handlers = new Map<string, Set<LiveKitEventHandler>>();
  async connect(url: string, token: string): Promise<void> {
    this.connectCalls.push({ url, token });
  }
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
  registerTextStreamHandler(): void {}
  unregisterTextStreamHandler(): void {}
}

function makeRoomFactory(rooms: FakeRoom[]): LiveKitRoomFactory {
  return {
    createRoom: () => {
      const room = new FakeRoom();
      rooms.push(room);
      return room;
    },
  };
}

function makeJsonResponse(body: unknown, status = 200): Response {
  return new Response(JSON.stringify(body), {
    status,
    headers: { "Content-Type": "application/json" },
  });
}

function makeAuthResponse(overrides: Partial<AuthSessionResponse> = {}): AuthSessionResponse {
  return {
    user: {
      user_id: "usr_alice01",
      display_name: "Alice",
      username: "alice",
      provider: "local",
      created_at: "2026-12-29T00:00:00Z",
      updated_at: "2026-12-29T00:00:00Z",
      last_seen_at: "2026-12-29T00:00:00Z",
    },
    access_token: "at_super_secret_alice_token_value",
    access_expires_at: "2026-12-29T01:00:00Z",
    refresh_token: "rt_super_secret_alice_refresh_value",
    refresh_expires_at: "2027-01-29T00:00:00Z",
    family_id: "fam_01",
    auth_method: "local_login",
    ...overrides,
  };
}

async function waitFor(predicate: () => boolean, timeoutMs = 1000): Promise<void> {
  const deadline = Date.now() + timeoutMs;
  while (!predicate()) {
    if (Date.now() >= deadline) {
      throw new Error("Timed out waiting for condition");
    }
    await new Promise<void>((resolve) => setImmediate(resolve));
  }
}

interface RecordedCall {
  url: string;
  method: string;
  headers: Headers;
  cache?: RequestCache;
  bodyText: string;
}

function createDeferred<T>(): {
  promise: Promise<T>;
  resolve: (value: T) => void;
  reject: (reason?: unknown) => void;
} {
  let resolve!: (value: T) => void;
  let reject!: (reason?: unknown) => void;
  const promise = new Promise<T>((res, rej) => {
    resolve = res;
    reject = rej;
  });
  return { promise, resolve, reject };
}

test("ServerInfo preserves tri-state optional capability fields", async () => {
  const legacy: ServerInfo = {
    name: "Legacy",
    version: "0.1.0",
    protocol_version: "1",
    root_channel_id: "root",
    channel_count: 1,
  };
  const modernFalse: ServerInfo = {
    name: "Strict",
    version: "0.2.0",
    protocol_version: "1",
    root_channel_id: "root",
    channel_count: 1,
    auth_mode: "invite_only",
    allow_local_accounts: false,
    guest_direct_messages: false,
    admin_api_available: false,
  };

  let idx = 0;
  const fetchImpl: typeof fetch = async () => {
    idx += 1;
    return makeJsonResponse(idx === 1 ? legacy : modernFalse);
  };
  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);

  const parsedLegacy = await client.getServerInfo();
  assert.equal(parsedLegacy.auth_mode, undefined);
  assert.equal(parsedLegacy.allow_local_accounts, undefined);
  assert.equal(parsedLegacy.guest_direct_messages, undefined);
  assert.equal(parsedLegacy.admin_api_available, undefined);

  const parsedModern = await client.getServerInfo();
  assert.equal(parsedModern.auth_mode, "invite_only");
  assert.equal(parsedModern.allow_local_accounts, false);
  assert.equal(parsedModern.guest_direct_messages, false);
  assert.equal(parsedModern.admin_api_available, false);
});

test("Auth API client uses Cache-Control: no-store, header-only Bearer auth, and redacts secrets", async () => {
  const calls: RecordedCall[] = [];
  const authRes = makeAuthResponse();

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input.toString();
    const headers = new Headers(init?.headers);
    calls.push({
      url,
      method: (init?.method ?? "GET").toUpperCase(),
      headers,
      cache: init?.cache,
      bodyText: typeof init?.body === "string" ? init.body : "",
    });
    if (url.endsWith("/api/v1/auth/session")) {
      if (calls.length === 1) return makeJsonResponse(authRes);
      return makeJsonResponse(
        {
          error: {
            code: "invalid_credentials",
            message: "bad password=my-secret-pw invite_code=inv-secret-99 passphrase=pp-secret-77",
          },
        },
        401,
      );
    }
    if (url.endsWith("/api/v1/auth/refresh")) return makeJsonResponse(authRes);
    if (url.endsWith("/api/v1/auth/me")) {
      return makeJsonResponse({
        user: authRes.user,
        family_id: authRes.family_id,
        access_expires_at: authRes.access_expires_at,
        auth_method: authRes.auth_method,
      });
    }
    if (url.endsWith("/api/v1/auth/logout")) return new Response(null, { status: 204 });
    if (url.includes("/api/v1/channels/ch-1/token")) {
      return makeJsonResponse({
        url: "ws://127.0.0.1:7880",
        token: "join_jwt_value",
        channel_id: "ch-1",
        room_name: "room-ch-1",
        identity: "usr_alice01",
        display_name: "Alice",
        expires_at: "2026-12-29T01:00:00Z",
      });
    }
    return makeJsonResponse({}, 404);
  };

  const client = new MumboAPIClient("http://127.0.0.1:8080", fetchImpl);
  await client.createAuthSession({
    mode: "local_login",
    username: "alice",
    password: "my-secret-pw",
  });
  await assert.rejects(
    () =>
      client.createAuthSession({
        mode: "local_register",
        username: "alice",
        password: "my-secret-pw",
        invite_code: "inv-secret-99",
        passphrase: "pp-secret-77",
      }),
    (err: unknown) => {
      assert.ok(err instanceof MumboAPIError);
      assert.equal(err.code, "invalid_credentials");
      assert.equal(err.message.includes("my-secret-pw"), false);
      assert.equal(err.message.includes("inv-secret-99"), false);
      assert.equal(err.message.includes("pp-secret-77"), false);
      return true;
    },
  );
  await client.refreshAuthSession({ refresh_token: authRes.refresh_token });
  await client.getAuthMe(authRes.access_token);
  await client.logoutAuthSession({ refresh_token: authRes.refresh_token }, authRes.access_token);
  await client.requestJoinToken("ch-1", { identity: "usr_alice01", display_name: "Alice" }, authRes.access_token);
  await client.requestJoinToken("ch-1", { identity: "guest-1", display_name: "Guest" });

  for (const call of calls) {
    assert.equal(call.headers.get("cache-control"), "no-store", `missing no-store on ${call.url}`);
    assert.equal(call.cache, "no-store", `missing fetch cache no-store on ${call.url}`);
    assert.equal(call.url.includes(authRes.access_token), false);
    assert.equal(call.url.includes(authRes.refresh_token), false);
  }
  assert.equal(calls[3].headers.get("authorization"), `Bearer ${authRes.access_token}`);
  assert.equal(calls[4].headers.get("authorization"), `Bearer ${authRes.access_token}`);
  assert.equal(calls[5].headers.get("authorization"), `Bearer ${authRes.access_token}`);
  assert.equal(calls[6].headers.get("authorization"), null);

  assert.equal(
    redactSecretsFromError("echo invite_code=abc123 passphrase=xyz789").includes("abc123"),
    false,
  );
  assert.equal(
    redactSecretsFromError("echo invite_code=abc123 passphrase=xyz789").includes("xyz789"),
    false,
  );
});

test("Account auth error mapper returns static secret-free messages", () => {
  const cases: Array<[number, string, string]> = [
    [401, "invalid_credentials", "Invalid username or password."],
    [409, "username_taken", "That username is already taken."],
    [403, "invalid_invite", "The invite code is invalid."],
    [403, "invite_required", "An invite code is required for this server."],
    [403, "invite_expired", "This invite code has expired."],
    [403, "invite_revoked", "This invite code has been revoked."],
    [403, "invite_exhausted", "This invite code has reached its usage limit."],
    [403, "local_accounts_disabled", "Local accounts are disabled on this server."],
    [403, "passphrase_required", "A server passphrase is required."],
    [403, "invalid_passphrase", "The server passphrase is incorrect."],
    [400, "invalid_request", "Please check your details and try again."],
    [400, "invalid_input", "Please check your details and try again."],
    [401, "refresh_token_reused", "Your session was revoked. Please sign in again."],
    [401, "session_revoked", "Your session was revoked. Please sign in again."],
    [429, "rate_limited", "Too many attempts. Please wait and try again."],
  ];
  for (const [status, code, expected] of cases) {
    const mapped = mapAccountAuthErrorMessage(
      new MumboAPIError(status, code, "raw-secret-server-detail"),
    );
    assert.equal(mapped, expected);
    assert.equal(mapped.includes("raw-secret-server-detail"), false);
  }
  assert.equal(isDirectMessageAccountRequiredError(new MumboAPIError(403, "account_required", "x")), true);
  assert.equal(isDirectMessageAccountRequiredError(new MumboAPIError(403, "forbidden", "x")), false);
});

test("AccountAuthModal policy helpers validate credentials and gate modes by ServerInfo", () => {
  assert.equal(validateAuthUsername("ab"), "Username must be at least 3 characters.");
  assert.equal(validateAuthUsername("a".repeat(65)), "Username must be 64 characters or fewer.");
  assert.equal(validateAuthUsername("bad user!"), "Username may only contain letters, numbers, '_', '-', and '.'.");
  assert.equal(validateAuthUsername("  Alice_01.- "), null);
  assert.equal(validateAuthRegistrationPassword("short"), "Password must be at least 8 characters.");
  assert.equal(validateAuthRegistrationPassword("p".repeat(129)), "Password must be 128 characters or fewer.");
  assert.equal(validateAuthRegistrationPassword("validpass1"), null);

  assert.deepEqual(
    getAvailableAccountAuthModes({ auth_mode: "invite_only", allow_local_accounts: false }),
    ["invite", "passphrase"],
  );
  assert.equal(
    getDefaultAccountAuthMode({ auth_mode: "invite_only", allow_local_accounts: false }),
    "invite",
  );
  assert.deepEqual(
    getAvailableAccountAuthModes({ auth_mode: "passphrase", allow_local_accounts: false }),
    ["passphrase", "invite"],
  );
  assert.equal(
    getDefaultAccountAuthMode({ auth_mode: "passphrase", allow_local_accounts: true }),
    "passphrase",
  );
  assert.equal(
    getDefaultAccountAuthMode({ auth_mode: "optional", allow_local_accounts: true }),
    "local_login",
  );

  const inviteRegInfo = { auth_mode: "invite_only", allow_local_accounts: true };
  assert.equal(
    canSubmitAccountAuthForm({
      mode: "local_register",
      serverInfo: inviteRegInfo,
      username: "alice",
      password: "password123",
      displayName: "Alice",
      inviteCode: "",
      passphrase: "",
    }),
    false,
  );
  assert.equal(
    canSubmitAccountAuthForm({
      mode: "local_register",
      serverInfo: inviteRegInfo,
      username: "alice",
      password: "password123",
      displayName: "Alice",
      inviteCode: "INV-1",
      passphrase: "",
    }),
    true,
  );
  assert.deepEqual(
    buildAccountAuthRequest({
      mode: "local_register",
      serverInfo: inviteRegInfo,
      username: "  Alice ",
      password: "password123",
      displayName: " Alice W ",
      inviteCode: " INV-1 ",
      passphrase: "ignored",
    }),
    {
      mode: "local_register",
      username: "alice",
      password: "password123",
      invite_code: "INV-1",
      display_name: "Alice W",
    },
  );
});

test("resolveEffectiveLocalIdentity enforces token > account > guest precedence", () => {
  assert.equal(
    resolveEffectiveLocalIdentity({
      activeJoinTokenIdentity: "usr_from_token",
      accountSummary: { user_id: "usr_from_account", is_guest: false },
      identity: "guest-1",
      hasActiveJoinToken: true,
    }),
    "usr_from_token",
  );
  assert.equal(
    resolveEffectiveLocalIdentity({
      activeJoinTokenIdentity: "usr_stale_token",
      accountSummary: { user_id: "usr_from_account", is_guest: false },
      identity: "guest-1",
      hasActiveJoinToken: false,
    }),
    "usr_from_account",
  );
  assert.equal(
    resolveEffectiveLocalIdentity({
      activeJoinTokenIdentity: null,
      accountSummary: { user_id: "usr_guest_session", is_guest: true },
      identity: "guest-1",
      hasActiveJoinToken: false,
    }),
    "guest-1",
  );
  assert.equal(
    effectiveLocalIdentityFromState({
      activeJoinTokenIdentity: null,
      accountSummary: buildAccountSummary(makeAuthResponse().user, "local_login"),
      identity: "guest-1",
    }),
    "usr_alice01",
  );
  assert.equal(
    shouldShowGuestDirectMessageBanner({
      activeDirectPeer: "bob",
      accountSummary: null,
      serverInfo: {
        name: "Srv",
        version: "1",
        protocol_version: "1",
        root_channel_id: "root",
        channel_count: 1,
        guest_direct_messages: false,
      },
      directMessageRequiresAccount: false,
      directMessagesByPeer: {},
    }),
    true,
  );
  assert.equal(
    shouldShowGuestDirectMessageBanner({
      activeDirectPeer: "bob",
      accountSummary: buildAccountSummary(makeAuthResponse().user, "local_login"),
      serverInfo: {
        name: "Srv",
        version: "1",
        protocol_version: "1",
        root_channel_id: "root",
        channel_count: 1,
        guest_direct_messages: false,
      },
      directMessageRequiresAccount: true,
      directMessagesByPeer: {},
    }),
    false,
  );
});

test("Sign-in in channel re-mints Bearer join token, updates identity, reloads DMs, and never writes tokens to storage", async () => {
  const storage = new SpyStorage();
  const rooms: FakeRoom[] = [];
  const calls: RecordedCall[] = [];
  const authRes = makeAuthResponse();
  let joinCount = 0;

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input.toString();
    const headers = new Headers(init?.headers);
    calls.push({
      url,
      method: (init?.method ?? "GET").toUpperCase(),
      headers,
      cache: init?.cache,
      bodyText: typeof init?.body === "string" ? init.body : "",
    });
    if (url.endsWith("/healthz")) return makeJsonResponse({ status: "ok" });
    if (url.endsWith("/api/v1/server")) {
      return makeJsonResponse({
        name: "Test Mumbo",
        version: "0.2.0",
        protocol_version: "1",
        root_channel_id: "ch-1",
        channel_count: 1,
        auth_mode: "optional",
        allow_local_accounts: true,
        guest_direct_messages: false,
        admin_api_available: false,
      });
    }
    if (url.endsWith("/api/v1/channels")) {
      return makeJsonResponse({
        channels: [
          {
            id: "ch-1",
            parent_id: null,
            name: "Lobby",
            description: "",
            room_name: "room-lobby",
            position: 0,
            max_users: 0,
            is_root: true,
          },
        ],
      });
    }
    if (url.endsWith("/api/v1/presence")) return makeJsonResponse({ participants: [] });
    if (url.includes("/api/v1/channels/ch-1/messages") && (!init?.method || init.method === "GET")) {
      return makeJsonResponse({ messages: [], has_more: false });
    }
    if (url.includes("/api/v1/channels/ch-1/read-cursors")) {
      return makeJsonResponse({ channel_id: "ch-1", read_cursors: [], total_readers: 0 });
    }
    if (url.includes("/api/v1/channels/ch-1/live")) {
      return makeJsonResponse({ streams: [] });
    }
    if (url.endsWith("/api/v1/channels/ch-1/token")) {
      joinCount += 1;
      if (joinCount === 1) {
        return makeJsonResponse({
          url: "ws://127.0.0.1:7880",
          token: "guest_join_jwt",
          channel_id: "ch-1",
          room_name: "room-lobby",
          identity: "guest-jordan",
          display_name: "Jordan Guest",
          expires_at: "2026-12-29T01:00:00Z",
        });
      }
      assert.equal(headers.get("authorization"), `Bearer ${authRes.access_token}`);
      return makeJsonResponse({
        url: "ws://127.0.0.1:7880",
        token: "alice_account_join_jwt",
        channel_id: "ch-1",
        room_name: "room-lobby",
        identity: "usr_alice01",
        display_name: "Alice",
        expires_at: "2026-12-29T01:00:00Z",
      });
    }
    if (url.endsWith("/api/v1/auth/session")) return makeJsonResponse(authRes);
    if (url.endsWith("/api/v1/auth/logout")) return new Response(null, { status: 204 });
    if (url.includes("/api/v1/direct-messages?limit=")) {
      const auth = headers.get("authorization");
      if (auth === "Bearer alice_account_join_jwt") {
        return makeJsonResponse({
          conversations: [
            {
              peer_identity: "usr_bob02",
              peer_display_name: "Bob",
              last_message_id: "dm-1",
              last_message_sender_identity: "usr_bob02",
              last_message_preview: "Welcome back",
              last_message_at: "2026-12-29T00:05:00Z",
              unread_count: 1,
            },
          ],
          has_more: false,
        });
      }
      return makeJsonResponse({ conversations: [], has_more: false });
    }
    if (url.includes("/api/v1/direct-messages/usr_bob02?limit=")) {
      return makeJsonResponse({ messages: [], has_more: false });
    }
    if (url.endsWith("/api/v1/direct-messages/usr_bob02") && init?.method === "POST") {
      const body = JSON.parse(typeof init?.body === "string" ? init.body : "{}") as { body?: string };
      return makeJsonResponse({
        message: {
          id: "dm-sent-1",
          sender_identity: "usr_alice01",
          sender_display_name: "Alice",
          recipient_identity: "usr_bob02",
          body: body.body ?? "",
          created_at: "2026-12-29T00:06:00Z",
        },
      });
    }
    if (url.endsWith("/api/v1/channels/ch-1/messages") && init?.method === "POST") {
      const body = JSON.parse(typeof init?.body === "string" ? init.body : "{}") as { body?: string };
      return makeJsonResponse({
        message: {
          id: "msg-alice-1",
          channel_id: "ch-1",
          sender_identity: "usr_alice01",
          sender_display_name: "Alice",
          body: body.body ?? "",
          created_at: "2026-12-29T00:07:00Z",
        },
      });
    }
    if (url.endsWith("/api/v1/events/stream")) {
      return new Response("", { status: 200, headers: { "Content-Type": "text/event-stream" } });
    }
    return makeJsonResponse({}, 404);
  };

  const roomFactory = makeRoomFactory(rooms);
  const controller = new MumboWebClientController({
    transport: new LiveKitWebVoiceTransport({ roomFactory }),
    roomFactory,
    fetchImpl,
    storage,
  });
  controller.setServerUrl("http://127.0.0.1:8080");
  controller.setDisplayName("Jordan Guest");
  controller.setIdentity("guest-jordan");

  try {
    await controller.connectToServer();
    await controller.joinChannel("ch-1");
    controller.openDirectMessage("usr_bob02", "Bob");

    await controller.authenticateSession({
      mode: "local_login",
      username: "alice",
      password: "super-secret-password",
    });

    await waitFor(() => controller.getState().directConversations.length === 1);

    const state = controller.getState();
    assert.equal(isSignedInToAccount(state.accountSummary), true);
    assert.equal(state.accountSummary?.user_id, "usr_alice01");
    assert.equal(state.activeJoinTokenIdentity, "usr_alice01");
    assert.equal(state.identity, "usr_alice01");
    assert.equal(state.directMessageRequiresAccount, false);
    assert.equal(effectiveLocalIdentityFromState(state), "usr_alice01");
    assert.equal("access_token" in (state.accountSummary as unknown as Record<string, unknown>), false);
    assert.equal("refresh_token" in (state.accountSummary as unknown as Record<string, unknown>), false);

    // Ensure Room rebound onto Alice's account JWT and DM inbox used Alice's token.
    assert.ok(rooms.length >= 2);
    assert.equal(rooms[1].connectCalls[0]?.token, "alice_account_join_jwt");
    const postAuthDmList = calls.filter(
      (c) =>
        c.url.includes("/api/v1/direct-messages?limit=") &&
        c.headers.get("authorization") === "Bearer alice_account_join_jwt",
    );
    assert.ok(postAuthDmList.length >= 1);

    // Outbound channel and DM messages use effectiveLocalIdentity (`usr_alice01`).
    await controller.sendChatMessage("hello from alice");
    assert.equal(
      controller.getState().messagesByChannel["ch-1"]?.some((m) => m.senderId === "usr_alice01"),
      true,
    );
    assert.equal(await controller.sendDirectMessage("usr_bob02", "hi bob"), true);
    assert.equal(
      controller.getState().directMessagesByPeer.usr_bob02?.some((m) => m.senderId === "usr_alice01"),
      true,
    );

    // Zero writes of secrets or tokens to storage or toasts.
    const serializedWrites = JSON.stringify(storage.writes);
    assert.equal(serializedWrites.includes(authRes.access_token), false);
    assert.equal(serializedWrites.includes(authRes.refresh_token), false);
    assert.equal(serializedWrites.includes("super-secret-password"), false);
    const serializedToasts = JSON.stringify(controller.getState().toasts);
    assert.equal(serializedToasts.includes(authRes.access_token), false);
    assert.equal(serializedToasts.includes(authRes.refresh_token), false);

    // Sign out restores prior Guest identity (`guest-jordan`) and calls /api/v1/auth/logout.
    await controller.logoutAuthSession();
    assert.equal(controller.getState().accountSummary, null);
    assert.equal(controller.getState().activeJoinTokenIdentity, null);
    assert.equal(controller.getState().identity, "guest-jordan");
    assert.equal(controller.getState().joinedChannelId, null);
    const logoutCall = calls.find((c) => c.url.endsWith("/api/v1/auth/logout"));
    assert.ok(logoutCall);
    assert.equal(logoutCall.headers.get("authorization"), `Bearer ${authRes.access_token}`);
  } finally {
    controller.dispose();
  }
});

test("Failed post-sign-in re-mint clears stale Guest join token and never reuses it for DMs", async () => {
  const rooms: FakeRoom[] = [];
  const dmAuthHeaders: Array<string | null> = [];
  const authRes = makeAuthResponse();
  let joinAttempt = 0;

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input.toString();
    const headers = new Headers(init?.headers);
    if (url.endsWith("/healthz")) return makeJsonResponse({ status: "ok" });
    if (url.endsWith("/api/v1/server")) {
      return makeJsonResponse({
        name: "Test Mumbo",
        version: "0.2.0",
        protocol_version: "1",
        root_channel_id: "ch-1",
        channel_count: 1,
      });
    }
    if (url.endsWith("/api/v1/channels")) {
      return makeJsonResponse({
        channels: [
          {
            id: "ch-1",
            parent_id: null,
            name: "Lobby",
            description: "",
            room_name: "room-lobby",
            position: 0,
            max_users: 0,
            is_root: true,
          },
        ],
      });
    }
    if (url.endsWith("/api/v1/presence")) return makeJsonResponse({ participants: [] });
    if (url.includes("/api/v1/channels/ch-1/messages")) {
      return makeJsonResponse({ messages: [], has_more: false });
    }
    if (url.includes("/api/v1/channels/ch-1/read-cursors")) {
      return makeJsonResponse({ channel_id: "ch-1", read_cursors: [], total_readers: 0 });
    }
    if (url.includes("/api/v1/channels/ch-1/live")) return makeJsonResponse({ streams: [] });
    if (url.endsWith("/api/v1/channels/ch-1/token")) {
      joinAttempt += 1;
      if (joinAttempt === 1) {
        return makeJsonResponse({
          url: "ws://127.0.0.1:7880",
          token: "guest_stale_jwt",
          channel_id: "ch-1",
          room_name: "room-lobby",
          identity: "guest-1",
          display_name: "Guest",
          expires_at: "2026-12-29T01:00:00Z",
        });
      }
      return makeJsonResponse({ error: { code: "forbidden", message: "remint denied" } }, 403);
    }
    if (url.endsWith("/api/v1/auth/session")) return makeJsonResponse(authRes);
    if (url.includes("/api/v1/direct-messages?limit=")) {
      dmAuthHeaders.push(headers.get("authorization"));
      return makeJsonResponse({ conversations: [], has_more: false });
    }
    if (url.endsWith("/api/v1/events/stream")) {
      return new Response("", { status: 200, headers: { "Content-Type": "text/event-stream" } });
    }
    return makeJsonResponse({}, 404);
  };

  const roomFactory = makeRoomFactory(rooms);
  const controller = new MumboWebClientController({
    transport: new LiveKitWebVoiceTransport({ roomFactory }),
    roomFactory,
    fetchImpl,
  });
  controller.setServerUrl("http://127.0.0.1:8080");
  controller.setDisplayName("Guest");
  controller.setIdentity("guest-1");

  try {
    await controller.connectToServer();
    await controller.joinChannel("ch-1");
    dmAuthHeaders.length = 0;

    await controller.authenticateSession({
      mode: "local_login",
      username: "alice",
      password: "password123",
    });

    const state = controller.getState();
    assert.equal(state.joinedChannelId, null);
    assert.equal(state.activeJoinTokenIdentity, null);
    assert.equal(state.eventStreamState, "closed");
    assert.equal(dmAuthHeaders.length, 0);
    assert.equal(await controller.refreshDirectConversations(), false);
  } finally {
    controller.dispose();
  }
});

test("403 account_required maps to static privacy-safe DM copy with Sign In CTA", async () => {
  const rooms: FakeRoom[] = [];
  const fetchImpl: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input.toString();
    if (url.endsWith("/healthz")) return makeJsonResponse({ status: "ok" });
    if (url.endsWith("/api/v1/server")) {
      return makeJsonResponse({
        name: "Test Mumbo",
        version: "0.2.0",
        protocol_version: "1",
        root_channel_id: "ch-1",
        channel_count: 1,
        guest_direct_messages: false,
      });
    }
    if (url.endsWith("/api/v1/channels")) {
      return makeJsonResponse({
        channels: [
          {
            id: "ch-1",
            parent_id: null,
            name: "Lobby",
            description: "",
            room_name: "room-lobby",
            position: 0,
            max_users: 0,
            is_root: true,
          },
        ],
      });
    }
    if (url.endsWith("/api/v1/presence")) return makeJsonResponse({ participants: [] });
    if (url.includes("/api/v1/channels/ch-1/messages")) {
      return makeJsonResponse({ messages: [], has_more: false });
    }
    if (url.includes("/api/v1/channels/ch-1/read-cursors")) {
      return makeJsonResponse({ channel_id: "ch-1", read_cursors: [], total_readers: 0 });
    }
    if (url.includes("/api/v1/channels/ch-1/live")) return makeJsonResponse({ streams: [] });
    if (url.endsWith("/api/v1/channels/ch-1/token")) {
      return makeJsonResponse({
        url: "ws://127.0.0.1:7880",
        token: "guest_jwt",
        channel_id: "ch-1",
        room_name: "room-lobby",
        identity: "guest-1",
        display_name: "Guest",
        expires_at: "2026-12-29T01:00:00Z",
      });
    }
    if (url.includes("/api/v1/direct-messages?limit=")) {
      return makeJsonResponse({ conversations: [], has_more: false });
    }
    if (url.endsWith("/api/v1/direct-messages/peer-secret-id") && init?.method === "POST") {
      return makeJsonResponse(
        {
          error: {
            code: "account_required",
            message: "peer-secret-id secret-dm-body internal-stack",
          },
        },
        403,
      );
    }
    if (url.endsWith("/api/v1/events/stream")) {
      return new Response("", { status: 200, headers: { "Content-Type": "text/event-stream" } });
    }
    return makeJsonResponse({}, 404);
  };

  const roomFactory = makeRoomFactory(rooms);
  const controller = new MumboWebClientController({
    transport: new LiveKitWebVoiceTransport({ roomFactory }),
    roomFactory,
    fetchImpl,
  });
  controller.setServerUrl("http://127.0.0.1:8080");
  controller.setDisplayName("Guest");
  controller.setIdentity("guest-1");

  try {
    await controller.connectToServer();
    await controller.joinChannel("ch-1");
    const ok = await controller.sendDirectMessage("peer-secret-id", "secret-dm-body");
    assert.equal(ok, false);

    const state = controller.getState();
    assert.equal(state.directMessageRequiresAccount, true);
    const failed = state.directMessagesByPeer["peer-secret-id"]?.[0];
    assert.equal(failed?.status, "failed");
    assert.equal(failed?.errorMessage, DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE);

    const toast = state.toasts.find((t) => t.title === DIRECT_MESSAGE_SIGN_IN_REQUIRED_REASON);
    assert.ok(toast);
    assert.equal(toast.detail, DIRECT_MESSAGES_REQUIRE_ACCOUNT_MESSAGE);
    assert.equal(toast.actionLabel, "Sign In");
    assert.equal(toast.actionKind, "open_account_auth");

    const serializedToasts = JSON.stringify(state.toasts);
    assert.equal(serializedToasts.includes("peer-secret-id"), false);
    assert.equal(serializedToasts.includes("secret-dm-body"), false);
    assert.equal(serializedToasts.includes("internal-stack"), false);
  } finally {
    controller.dispose();
  }
});

test("Stale auth/me/refresh responses after disconnect or logout cannot resurrect a session", async () => {
  const deferredAuth = createDeferred<Response>();
  const deferredRefresh = createDeferred<Response>();
  const authRes = makeAuthResponse();
  let sessionCallCount = 0;

  const fetchImpl: typeof fetch = async (input) => {
    const url = typeof input === "string" ? input : input.toString();
    if (url.endsWith("/healthz")) return makeJsonResponse({ status: "ok" });
    if (url.endsWith("/api/v1/server")) {
      return makeJsonResponse({
        name: "Test Mumbo",
        version: "0.2.0",
        protocol_version: "1",
        root_channel_id: "ch-1",
        channel_count: 1,
      });
    }
    if (url.endsWith("/api/v1/channels")) return makeJsonResponse({ channels: [] });
    if (url.endsWith("/api/v1/presence")) return makeJsonResponse({ participants: [] });
    if (url.endsWith("/api/v1/auth/session")) {
      sessionCallCount += 1;
      return sessionCallCount === 1 ? deferredAuth.promise : makeJsonResponse(authRes);
    }
    if (url.endsWith("/api/v1/auth/refresh")) return deferredRefresh.promise;
    if (url.endsWith("/api/v1/auth/logout")) return new Response(null, { status: 204 });
    if (url.endsWith("/api/v1/events/stream")) {
      return new Response("", { status: 200, headers: { "Content-Type": "text/event-stream" } });
    }
    return makeJsonResponse({}, 404);
  };

  const roomFactory = makeRoomFactory([]);
  const controller = new MumboWebClientController({
    transport: new LiveKitWebVoiceTransport({ roomFactory }),
    roomFactory,
    fetchImpl,
  });
  controller.setServerUrl("http://127.0.0.1:8080");
  controller.setDisplayName("Guest");
  controller.setIdentity("guest-1");

  try {
    await controller.connectToServer();
    const staleSignIn = controller.authenticateSession({
      mode: "local_login",
      username: "alice",
      password: "password123",
    });
    await controller.disconnectServer();
    deferredAuth.resolve(makeJsonResponse(authRes));
    await assert.rejects(() => staleSignIn, (err: unknown) => {
      return err instanceof MumboAPIError && err.code === "stale_session";
    });
    assert.equal(controller.getState().accountSummary, null);

    await controller.connectToServer();
    await controller.authenticateSession({
      mode: "local_login",
      username: "alice",
      password: "password123",
    });
    assert.equal(controller.getState().accountSummary?.user_id, "usr_alice01");

    const staleRefresh = controller.refreshAuthSession();
    await controller.logoutAuthSession();
    deferredRefresh.resolve(makeJsonResponse(makeAuthResponse({ access_token: "at_resurrected" })));
    assert.equal(await staleRefresh, null);
    assert.equal(controller.getState().accountSummary, null);
  } finally {
    controller.dispose();
  }
});

test("joinChannel after out-of-channel sign-in preserves account display_name", async () => {
  const rooms: FakeRoom[] = [];
  const authRes = makeAuthResponse();
  let capturedJoinBody: { identity?: string; display_name?: string } | null = null;
  let capturedJoinAuth: string | null = null;

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input.toString();
    const headers = new Headers(init?.headers);
    if (url.endsWith("/healthz")) return makeJsonResponse({ status: "ok" });
    if (url.endsWith("/api/v1/server")) {
      return makeJsonResponse({
        name: "Test Mumbo",
        version: "0.2.0",
        protocol_version: "1",
        root_channel_id: "ch-1",
        channel_count: 1,
      });
    }
    if (url.endsWith("/api/v1/channels")) {
      return makeJsonResponse({
        channels: [
          {
            id: "ch-1",
            parent_id: null,
            name: "Lobby",
            description: "",
            room_name: "room-lobby",
            position: 0,
            max_users: 0,
            is_root: true,
          },
        ],
      });
    }
    if (url.endsWith("/api/v1/presence")) return makeJsonResponse({ participants: [] });
    if (url.includes("/api/v1/channels/ch-1/messages")) {
      return makeJsonResponse({ messages: [], has_more: false });
    }
    if (url.includes("/api/v1/channels/ch-1/read-cursors")) {
      return makeJsonResponse({ channel_id: "ch-1", read_cursors: [], total_readers: 0 });
    }
    if (url.includes("/api/v1/channels/ch-1/live")) return makeJsonResponse({ streams: [] });
    if (url.includes("/api/v1/direct-messages?limit=")) {
      return makeJsonResponse({ conversations: [], has_more: false });
    }
    if (url.endsWith("/api/v1/auth/session")) return makeJsonResponse(authRes);
    if (url.endsWith("/api/v1/channels/ch-1/token")) {
      capturedJoinAuth = headers.get("authorization");
      capturedJoinBody = JSON.parse(typeof init?.body === "string" ? init.body : "{}") as {
        identity?: string;
        display_name?: string;
      };
      return makeJsonResponse({
        url: "ws://127.0.0.1:7880",
        token: "alice_join_jwt",
        channel_id: "ch-1",
        room_name: "room-lobby",
        identity: "usr_alice01",
        display_name: "Alice",
        expires_at: "2026-12-29T01:00:00Z",
      });
    }
    if (url.endsWith("/api/v1/events/stream")) {
      return new Response("", { status: 200, headers: { "Content-Type": "text/event-stream" } });
    }
    return makeJsonResponse({}, 404);
  };

  const roomFactory = makeRoomFactory(rooms);
  const controller = new MumboWebClientController({
    transport: new LiveKitWebVoiceTransport({ roomFactory }),
    roomFactory,
    fetchImpl,
  });
  controller.setServerUrl("http://127.0.0.1:8080");
  controller.setIdentity("guest-1");

  try {
    await controller.connectToServer();
    await controller.authenticateSession({
      mode: "local_login",
      username: "alice",
      password: "password123",
    });
    assert.equal(await controller.joinChannel("ch-1"), true);
    assert.equal(capturedJoinAuth, `Bearer ${authRes.access_token}`);
    assert.deepEqual(capturedJoinBody, {
      identity: "usr_alice01",
      display_name: "Alice",
      preferred_audio_mix_mode: "mixed",
    });
  } finally {
    controller.dispose();
  }
});

test("AccountAuthModal, CSS, and copy adhere to zero-CDN and secret-clearing rules", () => {
  const modalSrc = fs.readFileSync(path.join(WEB_ROOT, "src/app/AccountAuthModal.tsx"), "utf8");
  const cssSrc = fs.readFileSync(path.join(WEB_ROOT, "src/styles/theme.css"), "utf8");
  const prefsSrc = fs.readFileSync(path.join(WEB_ROOT, "src/app/PreferencesModal.tsx"), "utf8");
  const treeSrc = fs.readFileSync(path.join(WEB_ROOT, "src/app/ChannelTreePane.tsx"), "utf8");
  const chatSrc = fs.readFileSync(path.join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");

  assert.equal(/https?:\/\//i.test(modalSrc), false);
  assert.equal(modalSrc.includes('type="password"'), true);
  assert.equal(modalSrc.includes('autoComplete="off"'), true);
  assert.equal(modalSrc.includes("clearSecrets()"), true);
  assert.equal(modalSrc.includes('window.addEventListener("keydown", onKeyDown, true)'), true);
  assert.equal(modalSrc.includes('window.removeEventListener("keydown", onKeyDown, true)'), true);
  assert.equal(modalSrc.includes("e.stopImmediatePropagation()"), true);
  assert.equal(prefsSrc.includes('window.addEventListener("keydown", onKeyDown);'), true);
  assert.equal(WEB_SESSION_MEMORY_NOTICE.toLowerCase().includes("memory"), true);

  // Mirror real DOM CAPTURING_PHASE -> BUBBLING_PHASE order (where keydown targets a child
  // element, not `window`): AccountAuthModal capture listener fires before PreferencesModal
  // bubble listener even though PreferencesModal mounted earlier.
  const win = new EventTarget();
  let prefsClosed = false;
  let authClosed = false;
  let submitting = true;
  win.addEventListener(
    "keydown",
    (e) => {
      if ((e as Event & { key?: string }).key === "Escape") {
        e.preventDefault();
        e.stopPropagation();
        e.stopImmediatePropagation();
        if (!submitting) authClosed = true;
      }
    },
    true,
  );
  win.addEventListener("keydown", (e) => {
    if ((e as Event & { key?: string }).key === "Escape") prefsClosed = true;
  });
  const makeEscEvent = () =>
    Object.assign(new Event("keydown", { bubbles: true, cancelable: true }), { key: "Escape" });
  const escWhileSubmitting = makeEscEvent();
  win.dispatchEvent(escWhileSubmitting);
  assert.equal(prefsClosed, false);
  assert.equal(authClosed, false);
  assert.equal(escWhileSubmitting.defaultPrevented, true);

  submitting = false;
  win.dispatchEvent(makeEscEvent());
  assert.equal(prefsClosed, false);
  assert.equal(authClosed, true);

  assert.equal(prefsSrc.includes("Sign In / Create Account"), true);
  assert.equal(prefsSrc.includes("Sign Out"), true);
  assert.equal(treeSrc.includes("btn-signin-mini"), true);
  assert.equal(chatSrc.includes("dm-guest-banner"), true);
  assert.equal(cssSrc.includes(".dm-guest-banner"), true);
  assert.equal(cssSrc.includes(".account-auth-modal"), true);
  assert.equal(cssSrc.includes(".btn-signin-mini"), true);
});

test("preferredDisplayLabel, preferredHandle, and buildAccountSummary never leak usr_ IDs", () => {
  assert.equal(
    preferredDisplayLabel({
      displayName: "Alice",
      username: "alice",
      userId: "usr_alice01",
      isGuest: false,
    }),
    "Alice",
  );
  assert.equal(
    preferredDisplayLabel({
      displayName: "usr_alice01",
      username: "@@alice",
      userId: "usr_alice01",
      isGuest: false,
    }),
    "alice",
  );
  assert.equal(
    preferredDisplayLabel({
      displayName: "   ",
      username: "",
      userId: "usr_alice01",
      isGuest: false,
    }),
    "Member",
  );
  assert.equal(
    preferredDisplayLabel({
      displayName: "usr_alice01",
      username: "usr_alice01",
      userId: "usr_alice01",
      isGuest: false,
    }),
    "Member",
  );
  assert.equal(
    preferredDisplayLabel({
      displayName: "",
      username: "",
      userId: "guest-jordan",
      isGuest: true,
    }),
    "guest-jordan",
  );
  assert.equal(
    preferredDisplayLabel({
      displayName: "usr_guest01",
      username: "",
      userId: "usr_guest01",
      isGuest: true,
    }),
    "Guest",
  );
  assert.equal(preferredHandle("@alice", "usr_alice01"), "alice");
  assert.equal(preferredHandle(undefined, "usr_alice01"), null);
  assert.equal(preferredHandle("usr_alice01", "usr_alice01"), null);
  assert.equal(preferredHandle(undefined, "guest-bob"), "guest-bob");

  const leakedSummary = buildAccountSummary(
    {
      ...makeAuthResponse().user,
      display_name: "usr_alice01",
      username: "alice",
    },
    "local_login",
  );
  assert.equal(leakedSummary.display_name, "alice");
  assert.equal(leakedSummary.user_id, "usr_alice01");

  const memberSummary = buildAccountSummary(
    {
      ...makeAuthResponse().user,
      display_name: "usr_alice01",
      username: undefined,
    },
    "local_login",
  );
  assert.equal(memberSummary.display_name, "Member");
  assert.equal(memberSummary.user_id, "usr_alice01");
});

test("sessionStorage auth persistence scopes by canonical URL, strips/rejects secrets, and checks <=60s expiry", () => {
  const sessionStore = new SpyStorage();
  const authRes = makeAuthResponse();
  const saved = savePersistedAuthSession(
    {
      canonical_server_url: "HTTP://127.0.0.1:8080/",
      user: {
        ...authRes.user,
        ...({ password: "MUST-NOT-PERSIST" } as Record<string, unknown>),
      },
      access_token: authRes.access_token,
      access_expires_at: authRes.access_expires_at,
      refresh_token: authRes.refresh_token,
      refresh_expires_at: authRes.refresh_expires_at,
      family_id: authRes.family_id,
      auth_method: authRes.auth_method,
    },
    sessionStore,
  );
  assert.equal(saved, true);
  const rawStored = sessionStore.getItem(SESSION_AUTH_STORAGE_KEY) ?? "";
  assert.equal(rawStored.includes("MUST-NOT-PERSIST"), false);
  assert.equal(rawStored.includes("password"), false);

  assert.equal(
    loadPersistedAuthSession("http://127.0.0.1:8080", sessionStore)?.user.user_id,
    "usr_alice01",
  );
  assert.equal(loadPersistedAuthSession("https://other.example:8443", sessionStore), null);

  // Guest sessions are rejected.
  assert.equal(
    savePersistedAuthSession(
      {
        canonical_server_url: "http://127.0.0.1:9090",
        user: { ...authRes.user, provider: "guest" },
        access_token: "at",
        access_expires_at: authRes.access_expires_at,
        refresh_token: "rt",
        refresh_expires_at: authRes.refresh_expires_at,
        family_id: "fam",
        auth_method: "guest",
      },
      sessionStore,
    ),
    false,
  );

  // Records tampered with forbidden secret fields are ignored AND scrubbed immediately on load.
  sessionStore.setItem(
    SESSION_AUTH_STORAGE_KEY,
    JSON.stringify({
      version: 1,
      sessions: {
        "http://127.0.0.1:8080": {
          version: 1,
          canonical_server_url: "http://127.0.0.1:8080",
          user: { ...authRes.user, password: "leaked" },
          access_token: authRes.access_token,
          access_expires_at: authRes.access_expires_at,
          refresh_token: authRes.refresh_token,
          refresh_expires_at: authRes.refresh_expires_at,
          family_id: authRes.family_id,
          auth_method: authRes.auth_method,
        },
      },
    }),
  );
  assert.equal(loadPersistedAuthSession("http://127.0.0.1:8080", sessionStore), null);
  assert.equal(sessionStore.getItem(SESSION_AUTH_STORAGE_KEY), null);

  // Invalid JSON and wrong version are also scrubbed immediately on load.
  sessionStore.setItem(SESSION_AUTH_STORAGE_KEY, "{not-valid-json");
  assert.equal(loadPersistedAuthSession("http://127.0.0.1:8080", sessionStore), null);
  assert.equal(sessionStore.getItem(SESSION_AUTH_STORAGE_KEY), null);

  sessionStore.setItem(SESSION_AUTH_STORAGE_KEY, JSON.stringify({ version: 2, sessions: {} }));
  assert.equal(loadPersistedAuthSession("http://127.0.0.1:8080", sessionStore), null);
  assert.equal(sessionStore.getItem(SESSION_AUTH_STORAGE_KEY), null);

  // Server A valid + Server B tampered: B is scrubbed immediately while A is preserved.
  sessionStore.setItem(
    SESSION_AUTH_STORAGE_KEY,
    JSON.stringify({
      version: 1,
      sessions: {
        "http://127.0.0.1:8080": {
          version: 1,
          canonical_server_url: "http://127.0.0.1:8080",
          user: authRes.user,
          access_token: authRes.access_token,
          access_expires_at: authRes.access_expires_at,
          refresh_token: authRes.refresh_token,
          refresh_expires_at: authRes.refresh_expires_at,
          family_id: authRes.family_id,
          auth_method: authRes.auth_method,
        },
        "http://127.0.0.1:9099": {
          version: 1,
          canonical_server_url: "http://127.0.0.1:9099",
          user: { ...authRes.user, password: "tampered-b-password" },
          access_token: "at_b",
          access_expires_at: authRes.access_expires_at,
          refresh_token: "rt_b",
          refresh_expires_at: authRes.refresh_expires_at,
          family_id: "fam_b",
          auth_method: "local_login",
        },
      },
    }),
  );
  clearPersistedAuthSession("http://127.0.0.1:9099", sessionStore);
  const afterScrubRaw = sessionStore.getItem(SESSION_AUTH_STORAGE_KEY) ?? "";
  assert.equal(afterScrubRaw.includes("tampered-b-password"), false);
  assert.equal(afterScrubRaw.includes("127.0.0.1:9099"), false);
  assert.equal(
    loadPersistedAuthSession("http://127.0.0.1:8080", sessionStore)?.user.user_id,
    "usr_alice01",
  );

  // Token expiry helper checks <= 60s leeway and invalid timestamps.
  const now = Date.parse("2026-12-29T00:00:00Z");
  assert.equal(AUTH_TOKEN_REFRESH_LEEWAY_MS, 60_000);
  assert.equal(isAuthTokenExpiringSoon("", "2026-12-29T01:00:00Z", now), true);
  assert.equal(isAuthTokenExpiringSoon("tok", "not-a-date", now), true);
  assert.equal(isAuthTokenExpiringSoon("tok", "2026-12-29T00:01:00Z", now), true);
  assert.equal(isAuthTokenExpiringSoon("tok", "2026-12-28T23:59:59Z", now), true);
  assert.equal(isAuthTokenExpiringSoon("tok", "2026-12-29T00:01:01Z", now), false);

  // stripSecretsForExport strips passwords/tokens and forces keepSignedIn/rememberPassword false.
  const bookmark: ServerBookmarkProfile & Record<string, unknown> = {
    serverUrl: "http://127.0.0.1:8080",
    label: "Local",
    authMode: "account",
    savedUsername: "alice",
    keepSignedIn: true,
    rememberPassword: true,
    password: "raw-password-value",
    access_token: "at_secret",
    refresh_token: "rt_secret",
    nested: {
      invite_code: "inv_1",
      passphrase: "pp_1",
      streamKey: "sk_1",
      keep_signed_in: true,
      label: "keep-me",
    },
  };
  const stripped = stripSecretsForExport(bookmark);
  const serialized = JSON.stringify(stripped);
  assert.equal(serialized.includes("raw-password-value"), false);
  assert.equal(serialized.includes("at_secret"), false);
  assert.equal(serialized.includes("rt_secret"), false);
  assert.equal(serialized.includes("inv_1"), false);
  assert.equal(serialized.includes("pp_1"), false);
  assert.equal(serialized.includes("sk_1"), false);
  assert.equal(stripped.keepSignedIn, false);
  assert.equal((stripped as Record<string, unknown>).rememberPassword, false);
  assert.equal(((stripped as Record<string, unknown>).nested as Record<string, unknown>).keep_signed_in, false);
  assert.equal(((stripped as Record<string, unknown>).nested as Record<string, unknown>).label, "keep-me");
  assert.equal(stripped.savedUsername, "alice");

  clearPersistedAuthSession("http://127.0.0.1:8080", sessionStore);
  assert.equal(sessionStore.getItem(SESSION_AUTH_STORAGE_KEY), null);
});

test("Pre-connect Account login, Disconnect preserving sessionStorage, proactive <=60s refresh, stale guard, and Sign Out", async () => {
  const localStorageSpy = new SpyStorage();
  const sessionStorageSpy = new SpyStorage();
  const rooms: FakeRoom[] = [];
  const callOrder: string[] = [];
  const tokenCalls: Array<{ auth: string | null; body: { identity?: string; display_name?: string } }> = [];
  let logoutCalls = 0;
  let refreshCount = 0;
  let fakeNowMs = Date.parse("2026-12-29T00:00:00Z");
  let refreshMode: "ok" | "401" | "deferred" = "ok";
  let deferredRefresh: ReturnType<typeof createDeferred<Response>> | null = null;
  let authFailNext = false;

  const initialAuth = makeAuthResponse({
    user: {
      ...makeAuthResponse().user,
      display_name: "usr_alice01",
      username: "alice",
    },
    access_token: "at_initial_login",
    access_expires_at: "2026-12-29T00:00:45Z", // 45s left -> triggers proactive <=60s refresh on reconnect
    refresh_token: "rt_initial_login",
  });
  const rotatedAuth = makeAuthResponse({
    user: {
      ...makeAuthResponse().user,
      display_name: "usr_alice01",
      username: "alice",
    },
    access_token: "at_rotated_token",
    access_expires_at: "2026-12-29T01:00:00Z", // 60m left
    refresh_token: "rt_rotated_token",
  });

  const fetchImpl: typeof fetch = async (input, init) => {
    const url = typeof input === "string" ? input : input.toString();
    const headers = new Headers(init?.headers);
    if (url.endsWith("/api/v1/auth/session")) {
      callOrder.push("auth_session");
      if (authFailNext) {
        authFailNext = false;
        return makeJsonResponse(
          { error: { code: "invalid_credentials", message: "bad secret-pw-xyz" } },
          401,
        );
      }
      return makeJsonResponse(initialAuth);
    }
    if (url.endsWith("/api/v1/auth/refresh")) {
      callOrder.push("auth_refresh");
      refreshCount += 1;
      if (refreshMode === "401") {
        return makeJsonResponse({ error: { code: "session_revoked", message: "expired" } }, 401);
      }
      if (refreshMode === "deferred" && deferredRefresh) {
        return deferredRefresh.promise;
      }
      return makeJsonResponse(rotatedAuth);
    }
    if (url.endsWith("/api/v1/auth/logout")) {
      logoutCalls += 1;
      return new Response(null, { status: 204 });
    }
    if (url.endsWith("/healthz")) {
      callOrder.push("healthz");
      return makeJsonResponse({ status: "ok" });
    }
    if (url.endsWith("/api/v1/server")) {
      callOrder.push("server_info");
      return makeJsonResponse({
        name: "Test Mumbo",
        version: "0.2.0",
        protocol_version: "1",
        root_channel_id: "ch-1",
        channel_count: 1,
        auth_mode: "optional",
        allow_local_accounts: true,
      });
    }
    if (url.endsWith("/api/v1/channels")) {
      callOrder.push("channels");
      return makeJsonResponse({
        channels: [
          {
            id: "ch-1",
            parent_id: null,
            name: "Lobby",
            description: "",
            room_name: "room-lobby",
            position: 0,
            max_users: 0,
            is_root: true,
          },
        ],
      });
    }
    if (url.endsWith("/api/v1/presence")) return makeJsonResponse({ participants: [] });
    if (url.includes("/api/v1/channels/ch-1/messages")) return makeJsonResponse({ messages: [], has_more: false });
    if (url.includes("/api/v1/channels/ch-1/read-cursors")) {
      return makeJsonResponse({ channel_id: "ch-1", read_cursors: [], total_readers: 0 });
    }
    if (url.includes("/api/v1/channels/ch-1/live")) return makeJsonResponse({ streams: [] });
    if (url.includes("/api/v1/direct-messages?limit=")) {
      return makeJsonResponse({ conversations: [], has_more: false });
    }
    if (url.endsWith("/api/v1/channels/ch-1/token")) {
      callOrder.push("join_token");
      const body = JSON.parse(typeof init?.body === "string" ? init.body : "{}") as {
        identity?: string;
        display_name?: string;
      };
      tokenCalls.push({ auth: headers.get("authorization"), body });
      return makeJsonResponse({
        url: "ws://127.0.0.1:7880",
        token: "alice_join_jwt",
        channel_id: "ch-1",
        room_name: "room-lobby",
        identity: "usr_alice01",
        display_name: body.display_name ?? "alice",
        expires_at: "2026-12-29T01:00:00Z",
      });
    }
    if (url.endsWith("/api/v1/events/stream")) {
      return new Response("", { status: 200, headers: { "Content-Type": "text/event-stream" } });
    }
    return makeJsonResponse({}, 404);
  };

  const roomFactory = makeRoomFactory(rooms);
  const controller = new MumboWebClientController({
    transport: new LiveKitWebVoiceTransport({ roomFactory }),
    roomFactory,
    fetchImpl,
    storage: localStorageSpy,
    sessionStorage: sessionStorageSpy,
    nowMs: () => fakeNowMs,
  });
  controller.setServerUrl("http://127.0.0.1:8080/");
  controller.setIdentity("guest-jordan");

  try {
    // 1. Pre-connect failure stays on WelcomeView with redacted message and zero join calls.
    authFailNext = true;
    const failedOk = await controller.connectWithAccount({
      username: "alice",
      password: "secret-pw-xyz",
      keepSignedIn: true,
    });
    assert.equal(failedOk, false);
    assert.equal(controller.getState().serverConnected, false);
    assert.equal(controller.getState().serverError, "Invalid username or password.");
    assert.equal(tokenCalls.length, 0);
    assert.equal(sessionStorageSpy.getItem(SESSION_AUTH_STORAGE_KEY), null);
    assert.equal(JSON.stringify(localStorageSpy.writes).includes("secret-pw-xyz"), false);
    assert.equal(JSON.stringify(sessionStorageSpy.writes).includes("secret-pw-xyz"), false);

    // 2. Pre-connect login succeeds BEFORE speculative join token & uses username instead of usr_.
    callOrder.length = 0;
    const ok = await controller.connectWithAccount(
      { username: "alice", password: "correct-password-123", keepSignedIn: true },
      "http://127.0.0.1:8080/",
      { autoJoinChannelId: "ch-1" },
    );
    assert.equal(ok, true);
    assert.equal(callOrder[0], "auth_session");
    assert.ok(callOrder.indexOf("auth_session") < callOrder.indexOf("join_token"));
    assert.equal(tokenCalls.length, 1);
    assert.equal(tokenCalls[0].auth, `Bearer ${initialAuth.access_token}`);
    assert.equal(tokenCalls[0].body.display_name, "alice");
    assert.equal(tokenCalls[0].body.display_name?.startsWith("usr_"), false);

    // Reuses authenticated speculative token on joinChannel (zero double-join).
    assert.equal(await controller.joinChannel("ch-1"), true);
    assert.equal(tokenCalls.length, 1);

    // Verify localStorage has ZERO secrets/tokens/passwords and sessionStorage has ZERO passwords.
    assert.equal(JSON.stringify(localStorageSpy.writes).includes(initialAuth.access_token), false);
    assert.equal(JSON.stringify(localStorageSpy.writes).includes(initialAuth.refresh_token), false);
    assert.equal(JSON.stringify(localStorageSpy.writes).includes("correct-password-123"), false);
    const savedRaw = sessionStorageSpy.getItem(SESSION_AUTH_STORAGE_KEY) ?? "";
    assert.ok(savedRaw.includes(initialAuth.refresh_token));
    assert.equal(savedRaw.includes("correct-password-123"), false);
    assert.equal(savedRaw.includes("password"), false);

    // 3. Disconnect preserves sessionStorage and hydrates restoredAccountSummary (no usr_ leak).
    await controller.disconnectServer();
    assert.equal(controller.getState().serverConnected, false);
    assert.equal(controller.getState().accountSummary, null);
    assert.equal(controller.getState().restoredAccountSummary?.display_name, "alice");
    assert.equal(controller.getState().keepSignedInThisSession, true);
    assert.equal(controller.getState().identity, "guest-jordan");
    assert.ok(sessionStorageSpy.getItem(SESSION_AUTH_STORAGE_KEY));

    // 4. Cold-start tab reload hydration triggers zero network calls and zero auth prompts.
    const reloadedCallsStart = callOrder.length;
    const reloaded = new MumboWebClientController({
      transport: new LiveKitWebVoiceTransport({ roomFactory }),
      roomFactory,
      fetchImpl,
      storage: localStorageSpy,
      sessionStorage: sessionStorageSpy,
      nowMs: () => fakeNowMs,
    });
    try {
      reloaded.setServerUrl("http://127.0.0.1:8080");
      assert.equal(reloaded.getState().restoredAccountSummary?.display_name, "alice");
      assert.equal(reloaded.getState().keepSignedInThisSession, true);
      assert.equal(callOrder.length, reloadedCallsStart);

      // 5. Reconnect with <=60s access token triggers proactive refresh BEFORE join token.
      callOrder.length = 0;
      tokenCalls.length = 0;
      const reconnOk = await reloaded.connectToServer("http://127.0.0.1:8080", {
        autoJoinChannelId: "ch-1",
      });
      assert.equal(reconnOk, true);
      assert.equal(refreshCount, 1);
      assert.ok(callOrder.indexOf("auth_refresh") < callOrder.indexOf("join_token"));
      assert.equal(tokenCalls[0]?.auth, `Bearer ${rotatedAuth.access_token}`);
      assert.ok(
        (sessionStorageSpy.getItem(SESSION_AUTH_STORAGE_KEY) ?? "").includes(rotatedAuth.refresh_token),
      );

      // Fresh token (>60s remaining) skips refresh on next reconnect.
      await reloaded.disconnectServer();
      await reloaded.connectToServer("http://127.0.0.1:8080");
      assert.equal(refreshCount, 1);

      // 6. Stale refresh response after disconnectServer cannot resurrect session or overwrite storage.
      await reloaded.disconnectServer();
      fakeNowMs = Date.parse("2026-12-29T00:59:30Z"); // 30s left on rotated token
      refreshMode = "deferred";
      deferredRefresh = createDeferred<Response>();
      const inflightConnect = reloaded.connectToServer("http://127.0.0.1:8080");
      await waitFor(() => refreshCount === 2);
      await reloaded.disconnectServer();
      reloaded.setKeepSignedInThisSession(false);
      deferredRefresh.resolve(
        makeJsonResponse(makeAuthResponse({ access_token: "at_resurrected", refresh_token: "rt_resurrected" })),
      );
      assert.equal(await inflightConnect, false);
      assert.equal(reloaded.getState().accountSummary, null);
      assert.equal(sessionStorageSpy.getItem(SESSION_AUTH_STORAGE_KEY), null);

      // 7. Expired/revoked refresh (401) clears sessionStorage, stays on WelcomeView, no Guest fallback.
      savePersistedAuthSession(
        {
          canonical_server_url: "http://127.0.0.1:8080",
          user: initialAuth.user,
          access_token: "at_expired",
          access_expires_at: "2026-12-29T00:00:00Z",
          refresh_token: "rt_revoked",
          refresh_expires_at: "2027-01-29T00:00:00Z",
          family_id: "fam_01",
          auth_method: "local_login",
        },
        sessionStorageSpy,
      );
      refreshMode = "401";
      const expiredOk = await reloaded.connectToServer("http://127.0.0.1:8080");
      assert.equal(expiredOk, false);
      assert.equal(reloaded.getState().serverConnected, false);
      assert.equal(reloaded.getState().preconnectAuthMode, "account");
      assert.equal(reloaded.getState().serverError, "Your session expired. Please sign in again.");
      assert.equal(sessionStorageSpy.getItem(SESSION_AUTH_STORAGE_KEY), null);

      // 8. Sign Out from disconnected WelcomeView clears sessionStorage and revokes server session best-effort.
      savePersistedAuthSession(
        {
          canonical_server_url: "http://127.0.0.1:8080",
          user: initialAuth.user,
          access_token: rotatedAuth.access_token,
          access_expires_at: rotatedAuth.access_expires_at,
          refresh_token: rotatedAuth.refresh_token,
          refresh_expires_at: rotatedAuth.refresh_expires_at,
          family_id: rotatedAuth.family_id,
          auth_method: rotatedAuth.auth_method,
        },
        sessionStorageSpy,
      );
      await reloaded.logoutAuthSession();
      assert.equal(sessionStorageSpy.getItem(SESSION_AUTH_STORAGE_KEY), null);
      assert.equal(reloaded.getState().restoredAccountSummary, null);
      assert.equal(logoutCalls, 1);

      // 9. logoutAuthSession during an in-flight pre-connect refresh unlocks serverConnecting immediately
      //    and suppresses late rejection/resolution (no stuck UI, no stale error toast, no resurrection).
      savePersistedAuthSession(
        {
          canonical_server_url: "http://127.0.0.1:8080",
          user: initialAuth.user,
          access_token: "at_expiring",
          access_expires_at: "2026-12-29T00:00:00Z",
          refresh_token: "rt_inflight",
          refresh_expires_at: "2027-01-29T00:00:00Z",
          family_id: "fam_01",
          auth_method: "local_login",
        },
        sessionStorageSpy,
      );
      refreshMode = "deferred";
      deferredRefresh = createDeferred<Response>();
      const prevRefreshCount = refreshCount;
      const prevErrorToasts = reloaded.getState().toasts.filter((t) => t.tone === "error").length;
      const abortedConnect = reloaded.connectToServer("http://127.0.0.1:8080");
      await waitFor(() => refreshCount === prevRefreshCount + 1);
      assert.equal(reloaded.getState().serverConnecting, true);
      await reloaded.logoutAuthSession();
      assert.equal(reloaded.getState().serverConnecting, false);
      assert.equal(reloaded.getState().restoredAccountSummary, null);
      assert.equal(sessionStorageSpy.getItem(SESSION_AUTH_STORAGE_KEY), null);
      deferredRefresh.reject(new Error("late network failure after logout"));
      assert.equal(await abortedConnect, false);
      assert.equal(reloaded.getState().serverConnecting, false);
      assert.equal(reloaded.getState().accountSummary, null);
      assert.equal(reloaded.getState().serverError, null);
      assert.equal(
        reloaded.getState().toasts.filter((t) => t.tone === "error").length,
        prevErrorToasts,
      );
      assert.equal(sessionStorageSpy.getItem(SESSION_AUTH_STORAGE_KEY), null);

      // 10. Server A has a saved session -> direct connectToServer / connectWithAccount to Server B
      //     failing MUST clear A's restoredAccountSummary & keepSignedInThisSession from B's state,
      //     and Sign Out on B MUST leave A's sessionStorage record untouched.
      savePersistedAuthSession(
        {
          canonical_server_url: "http://127.0.0.1:8080",
          user: initialAuth.user,
          access_token: rotatedAuth.access_token,
          access_expires_at: rotatedAuth.access_expires_at,
          refresh_token: rotatedAuth.refresh_token,
          refresh_expires_at: rotatedAuth.refresh_expires_at,
          family_id: rotatedAuth.family_id,
          auth_method: rotatedAuth.auth_method,
        },
        sessionStorageSpy,
      );
      reloaded.setServerUrl("http://127.0.0.1:9099");
      reloaded.setServerUrl("http://127.0.0.1:8080");
      assert.equal(reloaded.getState().restoredAccountSummary?.display_name, "alice");
      assert.equal(reloaded.getState().keepSignedInThisSession, true);

      authFailNext = true;
      const bAccountFail = await reloaded.connectWithAccount(
        { username: "bob", password: "wrong-b-password", keepSignedIn: true },
        "http://127.0.0.1:9099",
      );
      assert.equal(bAccountFail, false);
      assert.equal(reloaded.getState().serverUrl, "http://127.0.0.1:9099");
      assert.equal(reloaded.getState().restoredAccountSummary, null);
      assert.equal(reloaded.getState().keepSignedInThisSession, false);
      await reloaded.logoutAuthSession();
      assert.equal(
        loadPersistedAuthSession("http://127.0.0.1:8080", sessionStorageSpy)?.refresh_token,
        rotatedAuth.refresh_token,
      );

      reloaded.setServerUrl("http://127.0.0.1:8080");
      assert.equal(reloaded.getState().restoredAccountSummary?.display_name, "alice");
      const bEmptyFail = await reloaded.connectWithAccount(
        { username: "", password: "", keepSignedIn: true },
        "http://127.0.0.1:9099",
      );
      assert.equal(bEmptyFail, false);
      assert.equal(reloaded.getState().restoredAccountSummary, null);
      assert.equal(reloaded.getState().keepSignedInThisSession, false);
      assert.equal(
        loadPersistedAuthSession("http://127.0.0.1:8080", sessionStorageSpy)?.refresh_token,
        rotatedAuth.refresh_token,
      );

      // Also test non-account connectToServer("http://127.0.0.1:9099") failing on unreachable B.
      const failingBFetch: typeof fetch = async (input) => {
        const url = typeof input === "string" ? input : input.toString();
        if (url.startsWith("http://127.0.0.1:9099")) {
          throw new Error("server B unreachable");
        }
        return fetchImpl(input);
      };
      const iso = new MumboWebClientController({
        transport: new LiveKitWebVoiceTransport({ roomFactory }),
        roomFactory,
        fetchImpl: failingBFetch,
        storage: localStorageSpy,
        sessionStorage: sessionStorageSpy,
        nowMs: () => fakeNowMs,
      });
      try {
        iso.setServerUrl("http://127.0.0.1:8080");
        assert.equal(iso.getState().restoredAccountSummary?.display_name, "alice");
        assert.equal(await iso.connectToServer("http://127.0.0.1:9099"), false);
        assert.equal(iso.getState().restoredAccountSummary, null);
        assert.equal(iso.getState().keepSignedInThisSession, false);
        assert.equal(
          loadPersistedAuthSession("http://127.0.0.1:8080", sessionStorageSpy)?.refresh_token,
          rotatedAuth.refresh_token,
        );
      } finally {
        iso.dispose();
      }
    } finally {
      reloaded.dispose();
    }
  } finally {
    controller.dispose();
  }
});

test("Issue #965 UI invariants: Leave Server footer, WelcomeView autofill, zero usr_ leaks, zero CDN", () => {
  const welcomeSrc = fs.readFileSync(path.join(WEB_ROOT, "src/app/WelcomeView.tsx"), "utf8");
  const treeSrc = fs.readFileSync(path.join(WEB_ROOT, "src/app/ChannelTreePane.tsx"), "utf8");
  const chatSrc = fs.readFileSync(path.join(WEB_ROOT, "src/app/ChatPane.tsx"), "utf8");
  const prefsSrc = fs.readFileSync(path.join(WEB_ROOT, "src/app/PreferencesModal.tsx"), "utf8");
  const appSrc = fs.readFileSync(path.join(WEB_ROOT, "src/app/App.tsx"), "utf8");
  const cssSrc = fs.readFileSync(path.join(WEB_ROOT, "src/styles/theme.css"), "utf8");

  // WelcomeView native autofill form & secret clearing.
  assert.equal(/<form\b/.test(welcomeSrc), true);
  assert.equal(welcomeSrc.includes('autoComplete="username"'), true);
  assert.equal(welcomeSrc.includes('type="password"'), true);
  assert.equal(welcomeSrc.includes('autoComplete="current-password"'), true);
  assert.equal(welcomeSrc.includes("Keep me signed in (this session)"), true);
  assert.equal(welcomeSrc.includes("Sign Out &amp; Clear Session"), true);
  assert.equal(welcomeSrc.includes("clearAccountPassword()"), true);
  assert.equal(welcomeSrc.includes("preferredDisplayLabel"), true);
  assert.equal(/https?:\/\//i.test(welcomeSrc.replace('placeholder="http://127.0.0.1:8080"', "")), false);

  // ChannelTreePane footer Leave Server visible for both Guest and signed-in accounts, no user_id leak.
  assert.equal(treeSrc.includes("btn-leave-server-mini"), true);
  assert.equal(treeSrc.includes('aria-label="Leave Server"'), true);
  assert.equal(treeSrc.includes("onDisconnectServer"), true);
  assert.equal(treeSrc.includes("btn-signin-mini"), true);
  assert.equal(treeSrc.includes("signedInAccount.user_id"), false);
  assert.equal(treeSrc.includes("preferredDisplayLabel"), true);
  assert.equal(treeSrc.includes("preferredHandle"), true);
  // Leave Server button sits outside the {!signedInAccount && ...} block so both modes render it.
  const actionsIdx = treeSrc.indexOf('class="channels-footer-actions"');
  const signInIdx = treeSrc.indexOf("btn-signin-mini", actionsIdx);
  const leaveIdx = treeSrc.indexOf("btn-leave-server-mini", actionsIdx);
  assert.ok(actionsIdx > 0 && signInIdx > actionsIdx && leaveIdx > signInIdx);

  // ChatPane & PreferencesModal avoid usr_ leaks (raw user_id strictly in User ID row).
  assert.equal(chatSrc.includes("preferredDisplayLabel"), true);
  assert.equal(chatSrc.includes("isInternalUserId(c.peer_display_name)"), true);
  assert.equal(prefsSrc.includes("preferredDisplayLabel"), true);
  assert.equal(prefsSrc.includes("preferredHandle"), true);
  assert.equal(prefsSrc.includes("Keep me signed in (this session)"), true);
  assert.equal(prefsSrc.includes("<span>User ID</span>"), true);
  assert.equal(prefsSrc.includes("{signedInAccount.user_id}"), true);

  // App wires pre-connect & footer disconnect callbacks.
  assert.equal(appSrc.includes("onDisconnectServer={() => void controller.disconnectServer()}"), true);
  assert.equal(appSrc.includes("controller.connectWithAccount(credentials)"), true);
  assert.equal(appSrc.includes("controller.setKeepSignedInThisSession(enabled)"), true);
  assert.equal(appSrc.includes("controller.setPreconnectAuthMode(mode)"), true);

  // Styles are zero-CDN static chrome rules.
  assert.equal(cssSrc.includes(".btn-leave-server-mini"), true);
  assert.equal(cssSrc.includes(".welcome-restored-session"), true);
  assert.equal(cssSrc.includes(".welcome-auth-mode"), true);
  assert.equal(/https?:\/\//i.test(cssSrc), false);
});
