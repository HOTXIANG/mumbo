import assert from "node:assert/strict";
import test from "node:test";
import { HttpOpsAPIClient, OpsAPIError } from "../src/api/client.ts";
import { MOCK_REFERENCE_MS, MockOpsAPIClient } from "../src/api/mock.ts";
import { parseRoute, routeHref, ROUTES } from "../src/app/routeUtils.ts";
import {
  buildChannelUpdatePatch,
  createChannelEditDraft,
} from "../src/features/channels/channelModel.ts";
import { deriveSecurityWarnings } from "../src/features/dashboard/warnings.ts";
import {
  deriveInviteStatus,
  formatInviteUsage,
  parseInviteDraft,
} from "../src/features/invites/inviteModel.ts";

function jsonResponse(body: unknown, status = 200): Response {
  return new Response(status === 204 ? null : JSON.stringify(body), {
    status,
    headers: status === 204 ? undefined : { "Content-Type": "application/json" },
  });
}

test("parseRoute resolves #/invites and ROUTES includes invites", () => {
  assert.equal(parseRoute("#/invites"), "invites");
  assert.equal(routeHref("invites"), "#/invites");
  assert.ok(ROUTES.some((r) => r.id === "invites" && r.minRole === "viewer" && r.implemented));
});

test("HttpOpsAPIClient calls all 12 new admin endpoints with CSRF and If-Match", async () => {
  const calls: Array<{ url: string; method: string; headers: Headers; body: string | null }> = [];
  const client = new HttpOpsAPIClient({
    csrfToken: "csrf-sync-test",
    fetchImpl: async (input, init) => {
      const headers = new Headers(init?.headers);
      const body = typeof init?.body === "string" ? init.body : null;
      calls.push({ url: String(input), method: init?.method ?? "GET", headers, body });
      if (init?.method === "DELETE" && String(input).includes("/invites/")) {
        return jsonResponse(null, 204);
      }
      return jsonResponse({ ok: true });
    },
  });

  await client.listInvites(false);
  await client.createInvite({ label: "Beta", max_uses: 5 });
  await client.updateInvite("inv/1", { label: "Updated", version: 2 }, 2);
  await client.revokeInvite("inv/1", 3);
  await client.deleteInvite("inv/1", 4);
  await client.getChannelACL("ch-ops", { identity: "alice", role: "moderator" });
  await client.putChannelACL("ch-ops", { inherit_parent_acl: true, rules: [], version: 1 }, 1);
  await client.getParticipantStats("mumbo/room", "alice smith");
  await client.updateRoomMetadata("mumbo/room", { metadata: "{\"topic\":\"hi\"}", reason: "ops" });
  await client.updateParticipantSubscriptions("mumbo/room", "alice smith", {
    track_sids: ["TR_1"],
    subscribe: false,
  });
  await client.mintAdminChannelToken("ch-ops", { identity: "guest-1", can_publish: true });
  await client.resetUserBio("usr_001", { reason: "policy" });

  assert.equal(calls.length, 12);

  assert.equal(calls[0].method, "GET");
  assert.equal(calls[0].url, "/api/v1/admin/invites?include_revoked=false");

  assert.equal(calls[1].method, "POST");
  assert.equal(calls[1].url, "/api/v1/admin/invites");
  assert.equal(calls[1].headers.get("X-CSRF-Token"), "csrf-sync-test");

  assert.equal(calls[2].method, "PATCH");
  assert.equal(calls[2].url, "/api/v1/admin/invites/inv%2F1");
  assert.equal(calls[2].headers.get("If-Match"), "\"2\"");
  assert.equal(calls[2].headers.get("X-CSRF-Token"), "csrf-sync-test");

  assert.equal(calls[3].method, "POST");
  assert.equal(calls[3].url, "/api/v1/admin/invites/inv%2F1/revoke?version=3");
  assert.equal(calls[3].headers.get("If-Match"), "\"3\"");

  assert.equal(calls[4].method, "DELETE");
  assert.equal(calls[4].url, "/api/v1/admin/invites/inv%2F1?version=4");
  assert.equal(calls[4].headers.get("If-Match"), "\"4\"");

  assert.equal(calls[5].method, "GET");
  assert.equal(calls[5].url, "/api/v1/admin/channels/ch-ops/acl?identity=alice&role=moderator");

  assert.equal(calls[6].method, "PUT");
  assert.equal(calls[6].url, "/api/v1/admin/channels/ch-ops/acl");
  assert.equal(calls[6].headers.get("If-Match"), "\"1\"");

  assert.equal(calls[7].method, "GET");
  assert.equal(calls[7].url, "/api/v1/admin/rooms/mumbo%2Froom/participants/alice%20smith/stats");

  assert.equal(calls[8].method, "PUT");
  assert.equal(calls[8].url, "/api/v1/admin/rooms/mumbo%2Froom/metadata");
  assert.equal(calls[8].headers.get("X-CSRF-Token"), "csrf-sync-test");

  assert.equal(calls[9].method, "POST");
  assert.equal(calls[9].url, "/api/v1/admin/rooms/mumbo%2Froom/participants/alice%20smith/subscriptions");

  assert.equal(calls[10].method, "POST");
  assert.equal(calls[10].url, "/api/v1/admin/channels/ch-ops/token");

  assert.equal(calls[11].method, "DELETE");
  assert.equal(calls[11].url, "/api/v1/admin/users/usr_001/bio");
  assert.equal(calls[11].headers.get("X-CSRF-Token"), "csrf-sync-test");
  assert.deepEqual(JSON.parse(calls[11].body ?? "{}"), { reason: "policy" });
});

test("MockOpsAPIClient covers invites CRUD, optimistic conflicts, and RBAC", async () => {
  const mock = new MockOpsAPIClient({ role: "admin" });
  const initial = await mock.listInvites(true);
  assert.equal(initial.invites.length, 2);
  const activeOnly = await mock.listInvites(false);
  assert.equal(activeOnly.invites.length, 1);

  const created = await mock.createInvite({ label: "New Cohort", max_uses: 3 });
  assert.ok(created.code.startsWith("mumbo-inv-mock-"));
  assert.equal(created.invite.version, 1);

  await assert.rejects(
    () => mock.updateInvite(created.invite.id, { label: "Stale" }, 99),
    (err: unknown) => err instanceof OpsAPIError && err.status === 409,
  );

  const updated = await mock.updateInvite(created.invite.id, { label: "Updated", max_uses: 5 }, 1);
  assert.equal(updated.version, 2);
  const revoked = await mock.revokeInvite(created.invite.id, 2);
  assert.equal(revoked.active, false);
  await mock.deleteInvite(created.invite.id, revoked.version);

  mock.setRole("viewer");
  await assert.rejects(
    () => mock.createInvite({ label: "Nope" }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );
});

test("MockOpsAPIClient covers channel ACL, E2EE token guard, participant stats region masking, and bio reset", async () => {
  const mock = new MockOpsAPIClient({ role: "admin" });

  // ACL GET/PUT + conflict
  const acl = await mock.getChannelACL("ch-ops", { identity: "alice", role: "moderator" });
  assert.ok(acl.inherited_rules.length > 0);
  const saved = await mock.putChannelACL(
    "ch-ops",
    {
      inherit_parent_acl: true,
      rules: [
        {
          id: "r1",
          target_type: "everyone",
          inherit_to_children: false,
          allow: ["enter", "speak"],
        },
      ],
      version: acl.version,
    },
    acl.version,
  );
  assert.equal(saved.version, 1);
  await assert.rejects(
    () => mock.putChannelACL("ch-ops", { rules: [] }, 99),
    (err: unknown) => err instanceof OpsAPIError && err.status === 409,
  );

  // E2EE channel blocks agent/recorder token minting
  await assert.rejects(
    () => mock.mintAdminChannelToken("ch-ops-warroom", { identity: "bot-1", agent: true }),
    (err: unknown) => err instanceof OpsAPIError && err.status === 409 && err.code === "e2ee_incompatible_grant",
  );
  const tok = await mock.mintAdminChannelToken("ch-ops", { identity: "guest-1" });
  assert.ok(tok.token.includes("ch-ops"));

  // Room metadata & participant stats (admin sees region, moderator does not)
  const meta = await mock.updateRoomMetadata("mumbo-root", { metadata: "{\"topic\":\"ops\"}" });
  assert.equal(meta.ok, true);

  const rooms = await mock.listRooms();
  const activeRoom = rooms.rooms.find((r) => r.active);
  assert.ok(activeRoom);
  const parts = await mock.listRoomParticipants(activeRoom.room_name);
  assert.ok(parts.participants.length > 0);
  const targetUser = parts.participants[0].identity;

  const adminStats = await mock.getParticipantStats(activeRoom.room_name, targetUser);
  assert.equal(adminStats.region, "us-east-1");
  const sub = await mock.updateParticipantSubscriptions(activeRoom.room_name, targetUser, {
    track_sids: [adminStats.tracks[0].sid],
    subscribe: false,
  });
  assert.equal(sub.ok, true);

  mock.setRole("moderator");
  const modStats = await mock.getParticipantStats(activeRoom.room_name, targetUser);
  assert.equal(modStats.region, undefined);

  // Bio reset is available to moderator+
  const reset1 = await mock.resetUserBio("usr_001", { reason: "spam" });
  assert.equal(reset1.had_bio, true);
  assert.equal(reset1.profile.bio, "");
  const reset2 = await mock.resetUserBio("usr_001");
  assert.equal(reset2.had_bio, false);

  mock.setRole("viewer");
  await assert.rejects(
    () => mock.resetUserBio("usr_001"),
    (err: unknown) => err instanceof OpsAPIError && err.status === 403,
  );
});

test("inviteModel helpers validate drafts and derive statuses", () => {
  const active = {
    id: "inv_1",
    max_uses: 5,
    uses: 2,
    created_at: "2026-12-01T00:00:00Z",
    expires_at: "2027-01-01T00:00:00Z",
    updated_at: "2026-12-01T00:00:00Z",
    version: 1,
    active: true,
  };
  assert.equal(deriveInviteStatus(active, MOCK_REFERENCE_MS), "active");
  assert.equal(formatInviteUsage(active), "2 / 5");
  assert.equal(deriveInviteStatus({ ...active, max_uses: 2 }, MOCK_REFERENCE_MS), "exhausted");
  assert.equal(deriveInviteStatus({ ...active, expires_at: "2026-12-01T00:00:00Z" }, MOCK_REFERENCE_MS), "expired");
  assert.equal(deriveInviteStatus({ ...active, revoked_at: "2026-12-02T00:00:00Z" }, MOCK_REFERENCE_MS), "revoked");

  assert.equal(parseInviteDraft({ label: "", note: "", maxUses: "-1", expiresAt: "" }).ok, false);
  assert.equal(parseInviteDraft({ label: "", note: "", maxUses: "0", expiresAt: "bad-date" }).ok, false);
  const ok = parseInviteDraft({ label: " Ops ", note: "note", maxUses: "4", expiresAt: "2027-01-01T00:00:00Z" });
  assert.equal(ok.ok, true);
  if (ok.ok) {
    assert.equal(ok.create.label, "Ops");
    assert.equal(ok.create.max_uses, 4);
    assert.equal(ok.create.expires_at, "2027-01-01T00:00:00.000Z");
  }
});

test("buildChannelUpdatePatch supports extended channel attributes and password conflicts", () => {
  const ch = {
    id: "ch-1",
    parent_id: "root",
    name: "Studio",
    description: "Music room",
    position: 1,
    max_users: 10,
    temporary: false,
    has_password: true,
    audio_profile: "voice" as const,
    allow_screen_share: true,
    allow_video: true,
    e2ee_enabled: false,
    room_name: "mumbo-ch-1",
    created_at: "2026-12-01T00:00:00Z",
  };

  const draft = createChannelEditDraft(ch);
  draft.temporary = true;
  draft.audioProfile = "music_hifi";
  draft.e2eeEnabled = true;
  draft.allowScreenShare = false;
  draft.allowVideo = false;
  draft.clearPassword = true;

  const built = buildChannelUpdatePatch(ch, draft);
  assert.equal(built.ok, true);
  if (built.ok) {
    assert.equal(built.patch.temporary, true);
    assert.equal(built.patch.audio_profile, "music_hifi");
    assert.equal(built.patch.e2ee_enabled, true);
    assert.equal(built.patch.allow_screen_share, false);
    assert.equal(built.patch.allow_video, false);
    assert.equal(built.patch.clear_password, true);
  }

  draft.newPassword = "secret";
  const conflict = buildChannelUpdatePatch(ch, draft);
  assert.deepEqual(conflict, { ok: false, error: "password_conflict" });
});

test("deriveSecurityWarnings flags mcp_allow_admin_tools and missing passphrase hash", async () => {
  const mock = new MockOpsAPIClient({ scenario: "security-warnings" });
  const [overview, config] = await Promise.all([mock.getOverview(), mock.getConfig()]);
  const warnings = deriveSecurityWarnings({ overview, config, nowMs: MOCK_REFERENCE_MS });
  const ids = new Set(warnings.map((w) => w.id));
  assert.ok(ids.has("mcp_admin_tools_enabled"));
  assert.ok(ids.has("passphrase_hash_missing"));
});
