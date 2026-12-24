import assert from "node:assert/strict";
import { test } from "node:test";

import { CSRF_HEADER_NAME, HttpOpsAPIClient, OpsAPIError } from "../src/api/client.ts";
import { MOCK_REFERENCE_MS, MockOpsAPIClient } from "../src/api/mock.ts";
import type { AdminParticipantSummary } from "../src/api/types.ts";
import {
  MAX_REASON_LENGTH,
  validateConfirmDialogInput,
} from "../src/components/confirmDialogModel.ts";
import {
  applyModerationResponse,
  describePresenceFreshness,
  formatCapacityLabel,
  getModerationActionState,
  getMoveTargetOptions,
  getParticipantStatus,
  summarizeTrackPermissions,
} from "../src/features/rooms/roomModel.ts";

test("RBAC gating blocks viewer and enables moderator/admin with deafen unmute lock", () => {
  const normalParticipant: AdminParticipantSummary = {
    identity: "alice",
    display_name: "Alice",
    room_name: "mumbo-root",
    is_muted: false,
    is_deafened: false,
    was_muted_before_deafen: false,
    joined_at: "2026-12-24T11:00:00Z",
  };
  const deafenedParticipant: AdminParticipantSummary = {
    ...normalParticipant,
    identity: "carol",
    is_muted: true,
    is_deafened: true,
    was_muted_before_deafen: false,
  };

  const viewerState = getModerationActionState("viewer", normalParticipant);
  assert.equal(viewerState.canModerate, false);
  assert.equal(viewerState.canKick, false);
  assert.equal(viewerState.canMute, false);
  assert.equal(viewerState.canDeafen, false);
  assert.equal(viewerState.canMove, false);
  assert.equal(viewerState.unmuteDisabledReason, "role_denied");

  const modNormal = getModerationActionState("moderator", normalParticipant);
  assert.equal(modNormal.canModerate, true);
  assert.equal(modNormal.canKick, true);
  assert.equal(modNormal.canUnmute, true);
  assert.equal(modNormal.canDeafen, true);
  assert.equal(modNormal.canUndeafen, false);

  const modDeafened = getModerationActionState("moderator", deafenedParticipant);
  assert.equal(modDeafened.canUnmute, false);
  assert.equal(modDeafened.unmuteDisabledReason, "deafened");
  assert.equal(modDeafened.canUndeafen, true);
  assert.equal(modDeafened.canDeafen, false);
});

test("Deafen invariant forces muted=true and preserves was_muted_before_deafen on undeafen", async () => {
  // Even if server sends inconsistent is_deafened=true & is_muted=false, UI enforces muted=true.
  const inconsistent: AdminParticipantSummary = {
    identity: "ghost",
    display_name: "Ghost",
    room_name: "mumbo-root",
    is_muted: false,
    is_deafened: true,
    was_muted_before_deafen: false,
    joined_at: "2026-12-24T11:00:00Z",
  };
  const status = getParticipantStatus(inconsistent);
  assert.equal(status.isDeafened, true);
  assert.equal(status.isMuted, true);
  assert.equal(status.deafenImpliedMute, true);

  const client = new MockOpsAPIClient({ role: "moderator" });

  // Alice starts unmuted -> deafen -> idempotent re-deafen -> unmute rejected (409) -> undeafen restores unmuted.
  const d1 = await client.deafenParticipant("mumbo-root", "alice", {
    deafened: true,
    reason: "cooldown",
  });
  assert.equal(d1.deafened, true);
  assert.equal(d1.muted, true);
  assert.equal(d1.was_muted_before_deafen, false);
  assert.equal(d1.can_subscribe, false);

  // Idempotent re-deafen must preserve was_muted_before_deafen=false.
  const d2 = await client.deafenParticipant("mumbo-root", "alice", { deafened: true });
  assert.equal(d2.was_muted_before_deafen, false);

  // Unmuting while deafened returns 409 Conflict.
  await assert.rejects(
    () => client.muteParticipant("mumbo-root", "alice", { muted: false }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 409 && err.code === "participant_deafened",
  );

  // Undeafen restores Alice to unmuted.
  const u1 = await client.deafenParticipant("mumbo-root", "alice", { deafened: false });
  assert.equal(u1.deafened, false);
  assert.equal(u1.muted, false);
  assert.equal(u1.was_muted_before_deafen, false);
  assert.equal(u1.can_subscribe, true);

  // Bob starts muted -> deafen -> undeafen restores muted=true.
  const bd = await client.deafenParticipant("mumbo-root", "bob", { deafened: true });
  assert.equal(bd.deafened, true);
  assert.equal(bd.muted, true);
  assert.equal(bd.was_muted_before_deafen, true);

  const bu = await client.deafenParticipant("mumbo-root", "bob", { deafened: false });
  assert.equal(bu.deafened, false);
  assert.equal(bu.muted, true);
  assert.equal(bu.was_muted_before_deafen, false);

  // Carol starts deafened with was_muted_before_deafen=false; explicit mute while deafened keeps mute after undeafen.
  await client.muteParticipant("mumbo-ch-lobby", "carol", { muted: true });
  const cu = await client.deafenParticipant("mumbo-ch-lobby", "carol", { deafened: false });
  assert.equal(cu.deafened, false);
  assert.equal(cu.muted, true);

  // Verify applyModerationResponse mirrors server-returned was_muted_before_deafen & kick/move removals.
  const initialList = (await client.listRoomParticipants("mumbo-root")).participants;
  const afterDeafen = applyModerationResponse(initialList, {
    room_name: "mumbo-root",
    identity: "alice",
    action: "deafen",
    ok: true,
    deafened: true,
    muted: false, // server bug guard
    was_muted_before_deafen: false,
    can_subscribe: false,
  });
  const aliceAfterDeafen = afterDeafen.find((p) => p.identity === "alice")!;
  assert.equal(aliceAfterDeafen.is_deafened, true);
  assert.equal(aliceAfterDeafen.is_muted, true);
  assert.equal(aliceAfterDeafen.can_subscribe, false);

  const afterUndeafen = applyModerationResponse(afterDeafen, {
    room_name: "mumbo-root",
    identity: "alice",
    action: "deafen",
    ok: true,
    deafened: false,
    muted: true,
    was_muted_before_deafen: false,
    can_subscribe: true,
  });
  assert.equal(afterUndeafen.find((p) => p.identity === "alice")!.is_muted, true);

  const afterKick = applyModerationResponse(afterUndeafen, {
    room_name: "mumbo-root",
    identity: "alice",
    action: "kick",
    ok: true,
  });
  assert.equal(afterKick.some((p) => p.identity === "alice"), false);
});

test("Move capacity errors (409), same-room (400), viewer RBAC (403), and kick 404", async () => {
  const viewer = new MockOpsAPIClient({ role: "viewer" });
  await assert.rejects(
    () => viewer.kickParticipant("mumbo-root", "alice", { reason: "denied" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );
  await assert.rejects(
    () => viewer.moveParticipant("mumbo-root", "alice", { target_channel_id: "ch-lobby" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );

  const mod = new MockOpsAPIClient({ role: "moderator" });
  const channels = (await mod.listChannels()).channels;
  const rooms = (await mod.listRooms()).rooms;

  const moveOpts = getMoveTargetOptions(channels, "mumbo-root", rooms);
  const warRoom = moveOpts.find((o) => o.channelId === "ch-ops-warroom")!;
  assert.equal(warRoom.isFull, true);
  assert.equal(formatCapacityLabel(warRoom.currentUsers, warRoom.maxUsers), "2/2");

  // Moving into full War Room (2/2) returns 409 channel_full.
  await assert.rejects(
    () =>
      mod.moveParticipant("mumbo-root", "alice", {
        target_channel_id: "ch-ops-warroom",
        reason: "incident",
      }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 409 && err.code === "channel_full",
  );

  // Moving into same channel returns 400 invalid_request.
  await assert.rejects(
    () => mod.moveParticipant("mumbo-root", "alice", { target_channel_id: "root" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 400,
  );

  // Expanding War Room max_users allows the move.
  await mod.updateChannel("ch-ops-warroom", { max_users: 4 });
  const moved = await mod.moveParticipant("mumbo-root", "alice", {
    target_channel_id: "ch-ops-warroom",
    reason: "regroup",
  });
  assert.equal(moved.ok, true);
  assert.equal(moved.destination_room, "mumbo-ch-ops-warroom");

  // Kicking from old room now returns 404 participant_not_found.
  await assert.rejects(
    () => mod.kickParticipant("mumbo-root", "alice", { reason: "already moved" }),
    (err: unknown) =>
      err instanceof OpsAPIError && err.status === 404 && err.code === "participant_not_found",
  );
});

test("ConfirmDialog validation enforces required reason, max 256 chars, and typed confirmation", () => {
  assert.deepEqual(
    validateConfirmDialogInput({
      reason: "   ",
      requireReason: true,
      confirmText: "alice",
      typedValue: "alice",
    }),
    {
      valid: false,
      reasonError: "required",
      confirmTextError: null,
      trimmedReason: "",
    },
  );

  assert.deepEqual(
    validateConfirmDialogInput({
      reason: "Rule violation",
      requireReason: true,
      confirmText: "alice",
      typedValue: "bob",
    }),
    {
      valid: false,
      reasonError: null,
      confirmTextError: "mismatch",
      trimmedReason: "Rule violation",
    },
  );

  assert.deepEqual(
    validateConfirmDialogInput({
      reason: "x".repeat(MAX_REASON_LENGTH + 1),
      requireReason: false,
      typedValue: "",
    }),
    {
      valid: false,
      reasonError: "too_long",
      confirmTextError: null,
      trimmedReason: "x".repeat(MAX_REASON_LENGTH + 1),
    },
  );

  assert.deepEqual(
    validateConfirmDialogInput({
      reason: "  Spamming audio  ",
      requireReason: true,
      confirmText: "alice",
      typedValue: "alice",
    }),
    {
      valid: true,
      reasonError: null,
      confirmTextError: null,
      trimmedReason: "Spamming audio",
    },
  );
});

test("Presence freshness indicators and track permission summaries avoid secrets", async () => {
  const healthy = new MockOpsAPIClient({ scenario: "healthy" });
  const healthyRooms = await healthy.listRooms();
  const fresh = describePresenceFreshness(
    healthyRooms.source,
    healthyRooms.stale,
    healthyRooms.warning,
    healthyRooms.last_updated_at,
    MOCK_REFERENCE_MS,
  );
  assert.equal(fresh.source, "livekit_poll");
  assert.equal(fresh.severity, "ok");
  assert.equal(fresh.ageMinutes, 0);

  const degraded = new MockOpsAPIClient({ scenario: "degraded-livekit" });
  const degradedRooms = await degraded.listRooms();
  const stale = describePresenceFreshness(
    degradedRooms.source,
    degradedRooms.stale,
    degradedRooms.warning,
    degradedRooms.last_updated_at,
    MOCK_REFERENCE_MS,
  );
  assert.equal(stale.source, "webhook");
  assert.equal(stale.severity, "warn");
  assert.equal(stale.stale, true);
  assert.equal(stale.ageMinutes, 12);
  assert.ok(stale.warning);

  const tags = summarizeTrackPermissions({
    identity: "alice",
    display_name: "Alice",
    room_name: "mumbo-root",
    is_muted: false,
    is_deafened: false,
    was_muted_before_deafen: false,
    can_publish: true,
    can_subscribe: false,
    joined_at: "2026-12-24T11:00:00Z",
  });
  assert.deepEqual(tags, ["pub:on", "sub:off"]);
});

test("HttpOpsAPIClient calls moderation endpoints with encoded segments and CSRF header", async () => {
  const calls: Array<{ url: string; method: string; csrf: string | null; body: unknown }> = [];
  const client = new HttpOpsAPIClient({
    csrfToken: "csrf-mod",
    fetchImpl: async (input, init) => {
      calls.push({
        url: String(input),
        method: init?.method ?? "GET",
        csrf: new Headers(init?.headers).get(CSRF_HEADER_NAME),
        body: init?.body ? JSON.parse(String(init.body)) : undefined,
      });
      return new Response(
        JSON.stringify({ room_name: "r", identity: "u", action: "kick", ok: true }),
        { status: 200, headers: { "Content-Type": "application/json" } },
      );
    },
  });

  await client.kickParticipant("room A", "user/1", { reason: "test" });
  await client.muteParticipant("room A", "user/1", { muted: true, reason: "mute" });
  await client.deafenParticipant("room A", "user/1", { deafened: true });
  await client.moveParticipant("room A", "user/1", { target_channel_id: "ch-ops" });

  assert.equal(calls[0].url, "/api/v1/admin/rooms/room%20A/participants/user%2F1/kick");
  assert.equal(calls[1].url, "/api/v1/admin/rooms/room%20A/participants/user%2F1/mute");
  assert.equal(calls[2].url, "/api/v1/admin/rooms/room%20A/participants/user%2F1/deafen");
  assert.equal(calls[3].url, "/api/v1/admin/rooms/room%20A/participants/user%2F1/move");
  for (const call of calls) {
    assert.equal(call.method, "POST");
    assert.equal(call.csrf, "csrf-mod");
  }
});
