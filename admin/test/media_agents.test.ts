import assert from "node:assert/strict";
import { test } from "node:test";

import { CSRF_HEADER_NAME, HttpOpsAPIClient, OpsAPIError } from "../src/api/client.ts";
import { MockOpsAPIClient } from "../src/api/mock.ts";
import type { Channel } from "../src/api/types.ts";
import { canAccessRoute, parseRoute, routeHref } from "../src/app/routeUtils.ts";
import {
  classifyMediaError,
  formatAgentDispatchSummary,
  formatIngressSummary,
  getEgressStatusTone,
  getIngressStatusTone,
  getLiveStreamStatusTone,
  isChannelE2EEBlocked,
  isEgressActive,
  parseAttributesText,
  validateCreateAgentDispatchInput,
  validateCreateIngressInput,
  validateStartEgressInput,
} from "../src/features/media/mediaModel.ts";
import { MESSAGES } from "../src/i18n/messages.ts";

interface RecordedCall {
  url: string;
  method: string;
  csrf: string | null;
  auth: string | null;
  body: unknown;
}

test("HttpOpsAPIClient sends exact paths, queries, methods, and auth headers for all 9 media/agent endpoints", async () => {
  const calls: RecordedCall[] = [];
  const client = new HttpOpsAPIClient({
    csrfToken: "csrf-media-1",
    fetchImpl: async (input, init) => {
      const headers = new Headers(init?.headers);
      calls.push({
        url: String(input),
        method: init?.method ?? "GET",
        csrf: headers.get(CSRF_HEADER_NAME),
        auth: headers.get("Authorization"),
        body: init?.body ? JSON.parse(String(init.body)) : undefined,
      });
      return new Response(JSON.stringify({ ok: true }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    },
  });

  await client.listEgress({ roomName: "room A", active: true });
  await client.listEgress({ active: false });
  await client.startEgress("room/A", { layout: "speaker", audio_only: true, file_type: "MP4" });
  await client.stopEgress("eg/1");

  await client.listIngress({ roomName: "room B" });
  await client.createIngress({
    input_type: "RTMP_INPUT",
    name: "Studio",
    room_name: "mumbo-ch-lobby",
    participant_identity: "ingress-1",
    enabled: true,
  });
  await client.deleteIngress("in/1");

  await client.listAgentDispatches("ch/1");
  await client.createAgentDispatch("ch/1", {
    agent_name: "note-taker",
    metadata: "{\"lang\":\"en\"}",
    attributes: { mode: "summary" },
  });
  await client.deleteAgentDispatch("ch/1", "ad/9");

  assert.equal(calls[0].method, "GET");
  assert.equal(calls[0].url, "/api/v1/admin/egress?room_name=room+A&active=true");
  assert.equal(calls[0].csrf, null);

  assert.equal(calls[1].method, "GET");
  assert.equal(calls[1].url, "/api/v1/admin/egress?active=false");

  assert.equal(calls[2].method, "POST");
  assert.equal(calls[2].url, "/api/v1/admin/rooms/room%2FA/egress/start");
  assert.equal(calls[2].csrf, "csrf-media-1");
  assert.deepEqual(calls[2].body, { layout: "speaker", audio_only: true, file_type: "MP4" });

  assert.equal(calls[3].method, "POST");
  assert.equal(calls[3].url, "/api/v1/admin/egress/eg%2F1/stop");
  assert.equal(calls[3].csrf, "csrf-media-1");

  assert.equal(calls[4].method, "GET");
  assert.equal(calls[4].url, "/api/v1/admin/ingress?room_name=room+B");
  assert.equal(calls[4].csrf, null);

  assert.equal(calls[5].method, "POST");
  assert.equal(calls[5].url, "/api/v1/admin/ingress");
  assert.equal(calls[5].csrf, "csrf-media-1");

  assert.equal(calls[6].method, "DELETE");
  assert.equal(calls[6].url, "/api/v1/admin/ingress/in%2F1");
  assert.equal(calls[6].csrf, "csrf-media-1");

  assert.equal(calls[7].method, "GET");
  assert.equal(calls[7].url, "/api/v1/admin/channels/ch%2F1/agents");
  assert.equal(calls[7].csrf, null);

  assert.equal(calls[8].method, "POST");
  assert.equal(calls[8].url, "/api/v1/admin/channels/ch%2F1/agents");
  assert.equal(calls[8].csrf, "csrf-media-1");
  assert.deepEqual(calls[8].body, {
    agent_name: "note-taker",
    metadata: "{\"lang\":\"en\"}",
    attributes: { mode: "summary" },
  });

  assert.equal(calls[9].method, "DELETE");
  assert.equal(calls[9].url, "/api/v1/admin/channels/ch%2F1/agents/ad%2F9");
  assert.equal(calls[9].csrf, "csrf-media-1");

  // Bearer token mode sets Authorization and omits X-CSRF-Token.
  client.setBearerToken("ephemeral-token");
  await client.stopEgress("eg-2");
  assert.equal(calls[10].auth, "Bearer ephemeral-token");
  assert.equal(calls[10].csrf, null);
});

test("MockOpsAPIClient enforces RBAC (403), E2EE fail-closed (409), and CRUD updates", async () => {
  for (const role of ["viewer", "moderator"] as const) {
    const client = new MockOpsAPIClient({ role });
    // Reads are permitted for viewer/moderator
    const eg = await client.listEgress();
    assert.ok(eg.items.length >= 1);
    const ing = await client.listIngress();
    assert.ok(ing.items.length >= 1);
    const disp = await client.listAgentDispatches("ch-ops");
    assert.ok(disp.dispatches.length >= 1);

    // Mutations must return 403
    await assert.rejects(
      () => client.startEgress("mumbo-ch-ops", { audio_only: true }),
      (err: unknown) => err instanceof OpsAPIError && err.status === 403,
    );
    await assert.rejects(
      () => client.stopEgress(eg.items[0].egress_id),
      (err: unknown) => err instanceof OpsAPIError && err.status === 403,
    );
    await assert.rejects(
      () =>
        client.createIngress({
          room_name: "mumbo-ch-ops",
          participant_identity: "ing-denied",
        }),
      (err: unknown) => err instanceof OpsAPIError && err.status === 403,
    );
    await assert.rejects(
      () => client.deleteIngress(ing.items[0].ingress_id),
      (err: unknown) => err instanceof OpsAPIError && err.status === 403,
    );
    await assert.rejects(
      () => client.createAgentDispatch("ch-ops", { agent_name: "bot" }),
      (err: unknown) => err instanceof OpsAPIError && err.status === 403,
    );
    await assert.rejects(
      () => client.deleteAgentDispatch("ch-ops", disp.dispatches[0].id),
      (err: unknown) => err instanceof OpsAPIError && err.status === 403,
    );
  }

  const admin = new MockOpsAPIClient({ role: "admin" });

  // Fixtures contain active Egress, stream-key-present Ingress without raw key, and Agent dispatch.
  const activeEgress = await admin.listEgress({ active: true });
  assert.ok(activeEgress.items.length >= 1);
  assert.equal(isEgressActive(activeEgress.items[0].status), true);

  const initialIngress = await admin.listIngress();
  const rtmp = initialIngress.items.find((i) => i.has_stream_key);
  assert.ok(rtmp);
  assert.equal("stream_key" in (rtmp as unknown as Record<string, unknown>), false);

  // E2EE fail-closed enforcement on War Room (ch-ops-warroom / mumbo-ch-ops-warroom).
  await assert.rejects(
    () => admin.startEgress("mumbo-ch-ops-warroom", { audio_only: true }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 409 && err.code === "e2ee_recording_forbidden",
  );
  await assert.rejects(
    () => admin.createAgentDispatch("ch-ops-warroom", { agent_name: "note-taker" }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 409 && err.code === "e2ee_agent_forbidden",
  );

  // Start & stop Egress updates lists accurately.
  const started = await admin.startEgress("mumbo-ch-lobby", { file_type: "OGG", audio_only: true });
  assert.equal(started.recording_notice, true);
  assert.equal(started.egress.status, "EGRESS_ACTIVE");
  const lobbyActive = await admin.listEgress({ roomName: "mumbo-ch-lobby", active: true });
  assert.ok(lobbyActive.items.some((e) => e.egress_id === started.egress.egress_id));

  const stopped = await admin.stopEgress(started.egress.egress_id);
  assert.equal(stopped.egress.status, "EGRESS_COMPLETE");
  const afterStopActive = await admin.listEgress({ roomName: "mumbo-ch-lobby", active: true });
  assert.equal(
    afterStopActive.items.some((e) => e.egress_id === started.egress.egress_id),
    false,
  );

  // Create & delete Ingress updates lists accurately.
  const createdIngress = await admin.createIngress({
    input_type: "URL",
    name: "Backup HLS",
    room_name: "mumbo-ch-ops",
    participant_identity: "ingress-hls",
    url: "https://example.invalid/live.m3u8",
  });
  assert.equal(createdIngress.input_type, "URL_INPUT");
  assert.equal(createdIngress.has_stream_key, false);
  const opsIngress = await admin.listIngress({ roomName: "mumbo-ch-ops" });
  assert.ok(opsIngress.items.some((i) => i.ingress_id === createdIngress.ingress_id));

  await admin.deleteIngress(createdIngress.ingress_id);
  const afterDelIngress = await admin.listIngress({ roomName: "mumbo-ch-ops" });
  assert.equal(
    afterDelIngress.items.some((i) => i.ingress_id === createdIngress.ingress_id),
    false,
  );

  // Create & delete Agent dispatch updates lists accurately.
  const createdDispatch = await admin.createAgentDispatch("ch-lobby", {
    agent_name: "moderator-bot",
    attributes: { mode: "assist" },
  });
  const lobbyDispatches = await admin.listAgentDispatches("ch-lobby");
  assert.ok(lobbyDispatches.dispatches.some((d) => d.id === createdDispatch.id));

  const deletedDispatch = await admin.deleteAgentDispatch("ch-lobby", createdDispatch.id);
  assert.equal(deletedDispatch.deleted, true);
  const afterDelDispatches = await admin.listAgentDispatches("ch-lobby");
  assert.equal(
    afterDelDispatches.dispatches.some((d) => d.id === createdDispatch.id),
    false,
  );
});

test("mediaModel validation, error classification, and safe formatting", () => {
  const e2eeChannel: Channel = {
    id: "ch-secret",
    parent_id: "root",
    name: "Secret",
    description: "",
    position: 0,
    max_users: 0,
    room_name: "mumbo-ch-secret",
    e2ee_enabled: true,
    created_at: "2026-12-01T00:00:00Z",
  };
  const openChannel: Channel = { ...e2eeChannel, id: "ch-open", e2ee_enabled: false };

  assert.equal(isChannelE2EEBlocked(e2eeChannel), true);
  assert.equal(isChannelE2EEBlocked(openChannel), false);

  assert.deepEqual(
    validateStartEgressInput({ roomName: "mumbo-ch-secret", channel: e2eeChannel }),
    { ok: false, code: "e2ee_blocked" },
  );
  assert.deepEqual(
    validateStartEgressInput({ roomName: "mumbo-ch-open", fileType: "AVI", channel: openChannel }),
    { ok: false, code: "invalid_file_type" },
  );
  assert.deepEqual(
    validateStartEgressInput({ roomName: "mumbo-ch-open", fileType: "mp4", channel: openChannel }),
    { ok: true, roomName: "mumbo-ch-open", fileType: "MP4" },
  );

  assert.deepEqual(
    validateCreateIngressInput({
      inputType: "URL_INPUT",
      roomName: "mumbo-ch-open",
      participantIdentity: "ing-1",
    }),
    { ok: false, code: "url_required" },
  );
  assert.deepEqual(
    validateCreateIngressInput({
      inputType: "rtmp",
      roomName: "mumbo-ch-open",
      participantIdentity: "ing-1",
    }),
    { ok: true, inputType: "RTMP_INPUT", roomName: "mumbo-ch-open", participantIdentity: "ing-1", url: undefined },
  );

  assert.deepEqual(
    validateCreateAgentDispatchInput({ channel: e2eeChannel, agentName: "bot" }),
    { ok: false, code: "e2ee_blocked" },
  );
  assert.deepEqual(
    validateCreateAgentDispatchInput({ channel: openChannel, agentName: "a".repeat(129) }),
    { ok: false, code: "agent_name_too_long" },
  );
  assert.deepEqual(parseAttributesText("bad-line"), { ok: false, code: "invalid_attributes" });
  assert.deepEqual(parseAttributesText("mode=summary\ntier = pro"), {
    ok: true,
    attributes: { mode: "summary", tier: "pro" },
  });

  // 503 unavailable & 409 E2EE error mapping
  assert.equal(
    classifyMediaError(new OpsAPIError(503, "egress_unavailable", "disabled")).kind,
    "unavailable",
  );
  assert.equal(
    classifyMediaError(new OpsAPIError(503, "ingress_unavailable", "disabled")).kind,
    "unavailable",
  );
  assert.equal(
    classifyMediaError(new OpsAPIError(503, "livekit_unavailable", "disabled")).kind,
    "unavailable",
  );
  assert.equal(
    classifyMediaError(new OpsAPIError(409, "e2ee_recording_forbidden", "e2ee")).kind,
    "e2ee_blocked",
  );
  assert.equal(
    classifyMediaError(new OpsAPIError(409, "e2ee_agent_forbidden", "e2ee")).kind,
    "e2ee_blocked",
  );
  assert.equal(classifyMediaError(new OpsAPIError(403, "forbidden", "no")).kind, "forbidden");

  // Status tones & safe summary
  assert.equal(getEgressStatusTone("EGRESS_ACTIVE"), "ok");
  assert.equal(getEgressStatusTone("EGRESS_FAILED"), "danger");
  assert.equal(getIngressStatusTone("ENDPOINT_PUBLISHING"), "ok");
  assert.equal(getIngressStatusTone("ENDPOINT_ERROR"), "danger");

  const summary = formatIngressSummary({
    ingress_id: "in-1",
    name: "Studio",
    input_type: "RTMP_INPUT",
    room_name: "mumbo-ch-ops",
    participant_identity: "ingress-1",
    reusable: true,
    enabled: true,
    has_stream_key: true,
  });
  assert.equal(summary, "RTMP_INPUT · mumbo-ch-ops · ingress-1 · stream_key:configured");

  assert.equal(
    formatAgentDispatchSummary({
      id: "ad-1",
      agent_name: "bot",
      room_name: "mumbo-ch-ops",
      metadata: "hi",
      attributes: { b: "2", a: "1" },
    }),
    "meta:2B · attrs:a,b",
  );
});

test("routeUtils parses #/media for viewer+ and EN/ZH i18n keys exist", () => {
  assert.equal(parseRoute("#/media"), "media");
  assert.equal(parseRoute("#/media?tab=egress"), "media");
  assert.equal(routeHref("media"), "#/media");
  assert.equal(canAccessRoute("viewer", "media"), true);
  assert.equal(canAccessRoute("moderator", "media"), true);
  assert.equal(canAccessRoute("admin", "media"), true);

  assert.equal(MESSAGES.en["nav.media"].length > 0, true);
  assert.equal(MESSAGES.zh["nav.media"].length > 0, true);
});

test("listLiveStreams contract, E2EE ingress guard, and live stream helpers", async () => {
  const calls: RecordedCall[] = [];
  const client = new HttpOpsAPIClient({
    csrfToken: "csrf-live-1",
    fetchImpl: async (input, init) => {
      const headers = new Headers(init?.headers);
      calls.push({
        url: String(input),
        method: init?.method ?? "GET",
        csrf: headers.get(CSRF_HEADER_NAME),
        auth: headers.get("Authorization"),
        body: init?.body ? JSON.parse(String(init.body)) : undefined,
      });
      return new Response(JSON.stringify({ items: [] }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    },
  });

  await client.listLiveStreams();
  await client.listLiveStreams({ channelId: "ch/alpha", roomName: "room A" });
  assert.equal(calls[0].method, "GET");
  assert.equal(calls[0].url, "/api/v1/admin/live");
  assert.equal(calls[1].method, "GET");
  assert.equal(calls[1].url, "/api/v1/admin/live?channel_id=ch%2Falpha&room_name=room+A");

  // Viewer role can read live streams; admin cannot create ingress on E2EE channel.
  const viewerMock = new MockOpsAPIClient({ role: "viewer" });
  const initialLive = await viewerMock.listLiveStreams();
  assert.ok(initialLive.items.length >= 1);
  for (const item of initialLive.items) {
    assert.equal("stream_key" in (item as unknown as Record<string, unknown>), false);
    assert.equal("whip_url" in (item as unknown as Record<string, unknown>), false);
  }
  const filteredLive = await viewerMock.listLiveStreams({ channelId: "ch-lobby" });
  assert.ok(filteredLive.items.every((item) => item.channel_id === "ch-lobby"));

  const adminMock = new MockOpsAPIClient({ role: "admin" });
  await assert.rejects(
    () =>
      adminMock.createIngress({
        input_type: "WHIP_INPUT",
        room_name: "mumbo-ch-ops-warroom",
        participant_identity: "whip-denied",
      }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 409 && err.code === "e2ee_ingress_forbidden",
  );

  assert.equal(
    classifyMediaError(new OpsAPIError(409, "e2ee_ingress_forbidden", "e2ee")).kind,
    "e2ee_blocked",
  );

  const e2eeChannel: Channel = {
    id: "ch-e2ee",
    parent_id: "root",
    name: "E2EE",
    description: "",
    position: 0,
    max_users: 0,
    room_name: "mumbo-ch-e2ee",
    e2ee_enabled: true,
    created_at: "2026-12-01T00:00:00Z",
  };
  assert.deepEqual(
    validateCreateIngressInput({
      inputType: "WHIP_INPUT",
      roomName: "mumbo-ch-e2ee",
      participantIdentity: "whip-1",
      channel: e2eeChannel,
    }),
    { ok: false, code: "e2ee_blocked" },
  );

  assert.equal(getLiveStreamStatusTone("live"), "ok");
  assert.equal(getLiveStreamStatusTone("buffering"), "info");
  assert.equal(getLiveStreamStatusTone("pending"), "info");
  assert.equal(getLiveStreamStatusTone("error"), "danger");

  assert.ok(MESSAGES.en["media.live.title"].length > 0);
  assert.ok(MESSAGES.zh["media.live.title"].length > 0);
  assert.ok(MESSAGES.en["media.ingress.e2eeBlocked"].length > 0);
  assert.ok(MESSAGES.zh["media.ingress.e2eeBlocked"].length > 0);
});
