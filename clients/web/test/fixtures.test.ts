import assert from "node:assert/strict";
import fs from "node:fs";
import path from "node:path";
import { test } from "node:test";
import { fileURLToPath } from "node:url";

import { PUBLIC_EVENT_TYPES } from "../src/events.ts";
import type { PublicEvent } from "../src/events.ts";
import type {
  APIErrorEnvelope,
  Channel,
  JoinTokenResponse,
  MediaQoSSnapshot,
  PresenceResponse,
  ServerInfo,
} from "../src/index.ts";

const __dirname = path.dirname(fileURLToPath(import.meta.url));
const FIXTURES_DIR = path.resolve(__dirname, "../../../protocol/fixtures");

function loadFixture<T>(name: string): T {
  const raw = fs.readFileSync(path.join(FIXTURES_DIR, name), "utf8");
  return JSON.parse(raw) as T;
}

function assertRequiredKeys(obj: Record<string, unknown>, required: readonly string[], name: string): void {
  for (const key of required) {
    assert.ok(Object.hasOwn(obj, key), `${name} is missing required field "${key}"`);
  }
}

function withoutKey(obj: Record<string, unknown>, key: string): Record<string, unknown> {
  assert.ok(Object.hasOwn(obj, key), `expected fixture to contain key "${key}"`);
  const copy = { ...obj };
  delete copy[key];
  return copy;
}

function validateServerInfo(value: unknown): asserts value is ServerInfo {
  const obj = value as Record<string, unknown>;
  assertRequiredKeys(
    obj,
    ["name", "version", "protocol_version", "livekit_url", "root_channel_id", "channel_count"],
    "ServerInfo",
  );
  assert.equal(typeof obj.name, "string");
  assert.equal(typeof obj.livekit_url, "string");
  assert.equal(typeof obj.channel_count, "number");
}

function validateChannel(value: unknown): asserts value is Channel {
  const obj = value as Record<string, unknown>;
  assertRequiredKeys(
    obj,
    ["id", "parent_id", "name", "description", "position", "max_users", "room_name", "e2ee_enabled", "e2ee_mode", "created_at"],
    "Channel",
  );
  assert.equal(typeof obj.id, "string");
  assert.ok(obj.parent_id === null || typeof obj.parent_id === "string");
  assert.equal(typeof obj.room_name, "string");
}

function validateJoinTokenResponse(value: unknown): asserts value is JoinTokenResponse {
  const obj = value as Record<string, unknown>;
  assertRequiredKeys(
    obj,
    ["url", "token", "channel_id", "room_name", "identity", "display_name", "e2ee_enabled", "e2ee_mode", "expires_at", "token_ttl_seconds", "server_time"],
    "JoinTokenResponse",
  );
  assert.equal(typeof obj.token, "string");
  assert.equal(typeof obj.token_ttl_seconds, "number");
}

function validatePresenceResponse(value: unknown): asserts value is PresenceResponse {
  const obj = value as Record<string, unknown>;
  assertRequiredKeys(obj, ["participants"], "PresenceResponse");
  assert.ok(Array.isArray(obj.participants));
  for (const entry of obj.participants) {
    assertRequiredKeys(
      entry as Record<string, unknown>,
      ["identity", "display_name", "channel_id", "room_name", "is_muted", "joined_at"],
      "PresenceParticipant",
    );
  }
}

function validateMediaQoSSnapshot(value: unknown): asserts value is MediaQoSSnapshot {
  const obj = value as Record<string, unknown>;
  assertRequiredKeys(
    obj,
    ["connection_quality", "transport_type", "ice_state", "updated_at"],
    "MediaQoSSnapshot",
  );
  assert.ok(["unknown", "excellent", "good", "poor", "lost"].includes(String(obj.connection_quality)));
  assert.ok(["unknown", "udp", "tcp", "turn", "webtransport"].includes(String(obj.transport_type)));
  assert.ok(
    ["unknown", "new", "checking", "connected", "completed", "disconnected", "failed", "closed"].includes(
      String(obj.ice_state),
    ),
  );
}

function validateErrorEnvelope(value: unknown): asserts value is APIErrorEnvelope {
  const obj = value as Record<string, unknown>;
  assertRequiredKeys(obj, ["error"], "APIErrorEnvelope");
  assertRequiredKeys(obj.error as Record<string, unknown>, ["code", "message"], "ErrorDetail");
}

test("ServerInfo fixture matches contract and fails when required key is dropped", () => {
  const fixture = loadFixture<Record<string, unknown>>("server_info.json");
  validateServerInfo(fixture);
  assert.equal(fixture.name, "Mumbo");
  assert.equal(fixture.channel_count, 3);
  assert.throws(() => validateServerInfo(withoutKey(fixture, "livekit_url")));
});

test("Channel fixture matches contract and fails when required key is dropped", () => {
  const fixture = loadFixture<Record<string, unknown>>("channel.json");
  validateChannel(fixture);
  assert.equal(fixture.id, "general");
  assert.equal(fixture.room_name, "mumbo-general");
  assert.throws(() => validateChannel(withoutKey(fixture, "room_name")));
});

test("JoinTokenResponse fixture matches contract and fails when required key is dropped", () => {
  const fixture = loadFixture<Record<string, unknown>>("join_token_response.json");
  validateJoinTokenResponse(fixture);
  assert.equal(fixture.channel_id, "general");
  assert.equal(fixture.token, "synthetic-test-token-not-a-jwt");
  assert.throws(() => validateJoinTokenResponse(withoutKey(fixture, "token")));
});

test("PresenceResponse fixture matches contract and fails when required key is dropped", () => {
  const fixture = loadFixture<Record<string, unknown>>("presence_response.json");
  validatePresenceResponse(fixture);
  assert.equal(fixture.participants.length, 2);
  assert.equal(fixture.participants[0].identity, "alice");
  assert.throws(() => validatePresenceResponse(withoutKey(fixture, "participants")));
});

test("MediaQoSSnapshot fixture matches contract and fails when required key is dropped", () => {
  const fixture = loadFixture<Record<string, unknown>>("media_qos_snapshot.json");
  validateMediaQoSSnapshot(fixture);
  assert.equal(fixture.connection_quality, "excellent");
  assert.equal(fixture.transport_type, "udp");
  assert.equal(fixture.audio_codec, "audio/opus");
  assert.throws(() => validateMediaQoSSnapshot(withoutKey(fixture, "connection_quality")));
});

test("APIErrorEnvelope fixture matches contract and fails when required key is dropped", () => {
  const fixture = loadFixture<Record<string, unknown>>("error_response.json");
  validateErrorEnvelope(fixture);
  assert.equal(fixture.error.code, "channel_not_found");
  assert.throws(() => validateErrorEnvelope(withoutKey(fixture, "error")));
});

test("SSE event fixtures match OpenAPI contract", () => {
  const cases: Array<{ file: string; type: string; required: string[] }> = [
    {
      file: "sse_channel_created.json",
      type: "channel_created",
      required: ["id", "timestamp", "type", "channel_id", "room_name", "channel"],
    },
    {
      file: "sse_channel_updated.json",
      type: "channel_updated",
      required: ["id", "timestamp", "type", "channel_id", "room_name", "channel"],
    },
    {
      file: "sse_channel_deleted.json",
      type: "channel_deleted",
      required: ["id", "timestamp", "type", "channel_id"],
    },
    {
      file: "sse_presence_updated.json",
      type: "presence_updated",
      required: ["id", "timestamp", "type", "participants"],
    },
  ];

  for (const tc of cases) {
    const ev = loadFixture<PublicEvent & Record<string, unknown>>(tc.file);
    assertRequiredKeys(ev, tc.required, tc.file);
    assert.equal(ev.type, tc.type);
    assert.ok(PUBLIC_EVENT_TYPES.includes(ev.type));
    if (ev.channel !== undefined) {
      validateChannel(ev.channel);
    }
    assert.throws(() => assertRequiredKeys(withoutKey(ev, "type"), tc.required, tc.file));
  }

  const msgEvent = loadFixture<Record<string, unknown>>("sse_message_created.json");
  assertRequiredKeys(msgEvent, ["id", "timestamp", "type", "channel_id", "message"], "sse_message_created.json");
  assert.equal(msgEvent.type, "message_created");
  assertRequiredKeys(
    msgEvent.message as Record<string, unknown>,
    ["id", "seq", "client_msg_id", "scope", "sender_identity", "body", "format", "created_at"],
    "Message",
  );
  assert.throws(() =>
    assertRequiredKeys(
      withoutKey(msgEvent, "message"),
      ["id", "timestamp", "type", "channel_id", "message"],
      "sse_message_created.json",
    ),
  );
});
