import assert from "node:assert/strict";
import test from "node:test";
import {
  DualRoomServerLoopbackEngine,
  LOOPBACK_DEFAULT_GAIN,
  MumboAPIClient,
  WebAudioLocalLoopbackEngine,
  clampLoopbackGain,
  getServerLoopbackDisabledReason,
  redactLoopbackSession,
} from "../src/index.ts";
import type {
  LiveKitRemoteAudioTrackLike,
  LiveKitRoomFactory,
  LiveKitRoomLike,
  LoopbackSessionResponse,
} from "../src/index.ts";

function makeFakeSession(overrides: Partial<LoopbackSessionResponse> = {}): LoopbackSessionResponse {
  return {
    session_id: "web-lb-1",
    room_name: "mumbo-loopback-secret-room",
    url: "wss://lk.example.test",
    audio_profile: "music_hifi",
    publisher_identity: "pub-alice",
    subscriber_identity: "sub-alice",
    publisher_token: "SECRET_PUB_JWT_TOKEN",
    subscriber_token: "SECRET_SUB_JWT_TOKEN",
    token_ttl_seconds: 300,
    expires_at: "2026-12-25T00:00:00Z",
    ...overrides,
  };
}

test("clampLoopbackGain defaults to 0.8 and clamps out-of-range/NaN values", () => {
  assert.equal(LOOPBACK_DEFAULT_GAIN, 0.8);
  assert.equal(clampLoopbackGain(Number.NaN), 0.8);
  assert.equal(clampLoopbackGain(-1.5), 0);
  assert.equal(clampLoopbackGain(Number.NEGATIVE_INFINITY), 0);
  assert.equal(clampLoopbackGain(2.0), 1);
  assert.equal(clampLoopbackGain(Number.POSITIVE_INFINITY), 1);
  assert.equal(clampLoopbackGain(0.45), 0.45);
});

test("getServerLoopbackDisabledReason matches Apple benchmark rules", () => {
  assert.match(getServerLoopbackDisabledReason(false, null) ?? "", /Connect to a Mumbo server/);
  assert.match(
    getServerLoopbackDisabledReason(true, { server_loopback_enabled: false }) ?? "",
    /disabled by this server/,
  );
  assert.match(
    getServerLoopbackDisabledReason(true, {}) ?? "",
    /not advertised/,
  );
  assert.equal(getServerLoopbackDisabledReason(true, { server_loopback_enabled: true }), null);
});

test("redactLoopbackSession omits tokens and room_name", () => {
  const redacted = JSON.stringify(redactLoopbackSession(makeFakeSession()));
  assert.equal(redacted.includes("SECRET_PUB_JWT_TOKEN"), false);
  assert.equal(redacted.includes("SECRET_SUB_JWT_TOKEN"), false);
  assert.equal(redacted.includes("mumbo-loopback-secret-room"), false);
  assert.match(redacted, /\[REDACTED\]/);
});

test("WebAudioLocalLoopbackEngine routes getUserMedia through GainNode and respects deafen", async () => {
  let trackStopped = false;
  let closed = false;
  const gainNode = {
    gain: { value: 1 },
    connectedTo: null as unknown,
    connect(dest: unknown) {
      this.connectedTo = dest;
    },
    disconnect() {
      this.connectedTo = null;
    },
  };
  const sourceNode = {
    connectedTo: null as unknown,
    connect(dest: unknown) {
      this.connectedTo = dest;
    },
    disconnect() {
      this.connectedTo = null;
    },
  };
  const destination = { kind: "destination" };

  const engine = new WebAudioLocalLoopbackEngine({
    getUserMedia: async () => ({
      getTracks: () => [{ stop: () => { trackStopped = true; } }],
    }),
    createAudioContext: () => ({
      destination,
      createMediaStreamSource: () => sourceNode,
      createGain: () => gainNode,
      close: async () => {
        closed = true;
      },
    }),
  });

  await engine.start(0.8, false);
  assert.equal(engine.isRunning(), true);
  assert.equal(sourceNode.connectedTo, gainNode);
  assert.equal(gainNode.connectedTo, destination);
  assert.equal(gainNode.gain.value, 0.8);

  engine.setMuted(true);
  assert.equal(gainNode.gain.value, 0);

  engine.setMuted(false);
  assert.equal(gainNode.gain.value, 0.8);

  assert.equal(engine.setGain(1.5), 1);
  assert.equal(gainNode.gain.value, 1);

  await engine.stop();
  assert.equal(engine.isRunning(), false);
  assert.equal(trackStopped, true);
  assert.equal(closed, true);
});

test("DualRoomServerLoopbackEngine isolates pub/sub rooms, scales volume, and redacts errors", async () => {
  const connectedTokens: string[] = [];
  let disconnects = 0;
  let micEnabledCalls: boolean[] = [];
  const createdOptions: Array<{ webAudioMix?: boolean }> = [];
  const subListeners = new Map<string, Array<() => void>>();
  let remoteVolume = 1;
  let roomIndex = 0;

  const makeRoom = (): LiveKitRoomLike => {
    const idx = roomIndex++;
    return {
      isRecording: false,
      localParticipant: {
        identity: "p",
        async setMicrophoneEnabled(enabled: boolean) {
          micEnabledCalls.push(enabled);
        },
      },
      remoteParticipants: new Map([
        [
          "pub-alice",
          {
            identity: "pub-alice",
            audioTrackPublications: new Map([
              [
                "tr-1",
                {
                  track: {
                    setVolume(v: number) {
                      remoteVolume = v;
                    },
                  } as LiveKitRemoteAudioTrackLike,
                },
              ],
            ]),
          },
        ],
      ]),
      async connect(_url: string, token: string) {
        connectedTokens.push(token);
        if (token === "FAIL_SECRET_TOKEN") {
          throw new Error(`boom ${token}`);
        }
      },
      async disconnect() {
        disconnects += 1;
      },
      on(event: string, handler: (...args: unknown[]) => void) {
        if (idx === 1) {
          const list = subListeners.get(event) ?? [];
          list.push(() => handler());
          subListeners.set(event, list);
        }
        return this;
      },
      off(event: string) {
        if (idx === 1) subListeners.delete(event);
        return this;
      },
      registerTextStreamHandler() {},
      unregisterTextStreamHandler() {},
      registerByteStreamHandler() {},
      unregisterByteStreamHandler() {},
    };
  };

  const factory: LiveKitRoomFactory = {
    createRoom: (options) => {
      createdOptions.push(options);
      return makeRoom();
    },
  };

  let lastTelemetry: unknown = null;
  const engine = new DualRoomServerLoopbackEngine(factory, (tel) => {
    lastTelemetry = tel;
  });
  await engine.start(makeFakeSession(), 0.75, false);
  assert.equal(engine.isRunning(), true);
  assert.equal(createdOptions.length, 2);
  assert.equal(createdOptions[0].webAudioMix, false);
  assert.equal(createdOptions[1].webAudioMix, false);
  assert.deepEqual(connectedTokens, ["SECRET_PUB_JWT_TOKEN", "SECRET_SUB_JWT_TOKEN"]);
  assert.deepEqual(micEnabledCalls, [true]);
  assert.equal(remoteVolume, 0.75);

  // Late trackSubscribed applies current gain & deafen state.
  remoteVolume = 1;
  engine.setMuted(true);
  remoteVolume = 1;
  for (const fn of subListeners.get("trackSubscribed") ?? []) fn();
  assert.equal(remoteVolume, 0);

  engine.updateTelemetry({ rtt_ms: 19, jitter_ms: 1.2 });
  assert.equal((lastTelemetry as { rtt_ms?: number } | null)?.rtt_ms, 19);

  const stoppedId = await engine.stop();
  assert.equal(stoppedId, "web-lb-1");
  assert.equal(disconnects, 2);
  assert.equal(lastTelemetry, null);

  await assert.rejects(
    () => engine.start(makeFakeSession({ publisher_token: "FAIL_SECRET_TOKEN" }), 0.8, false),
    (err: unknown) => {
      assert.ok(err instanceof Error);
      assert.equal(err.message.includes("FAIL_SECRET_TOKEN"), false);
      return true;
    },
  );
});

test("MumboAPIClient calls POST and DELETE /api/v1/loopback/session idempotently", async () => {
  const calls: Array<{ method: string; url: string }> = [];
  const api = new MumboAPIClient("http://127.0.0.1:8080", async (input, init) => {
    const url = String(input);
    const method = init?.method ?? "GET";
    calls.push({ method, url });
    if (method === "POST" && url.endsWith("/api/v1/loopback/session")) {
      return new Response(JSON.stringify(makeFakeSession()), {
        status: 201,
        headers: { "Content-Type": "application/json" },
      });
    }
    if (method === "DELETE" && url.includes("/api/v1/loopback/session/")) {
      return new Response(null, { status: 204 });
    }
    return new Response(null, { status: 404 });
  });

  const session = await api.createLoopbackSession({ identity: "alice", display_name: "Alice" });
  assert.equal(session.session_id, "web-lb-1");
  await api.deleteLoopbackSession(session.session_id);
  assert.deepEqual(calls, [
    { method: "POST", url: "http://127.0.0.1:8080/api/v1/loopback/session" },
    { method: "DELETE", url: "http://127.0.0.1:8080/api/v1/loopback/session/web-lb-1" },
  ]);
});
