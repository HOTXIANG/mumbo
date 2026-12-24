import assert from "node:assert/strict";
import { describe, it } from "node:test";
import { HttpOpsAPIClient, OpsAPIError } from "../src/api/client.ts";
import { MockOpsAPIClient } from "../src/api/mock.ts";
import { canAccessRoute, parseRoute } from "../src/app/routeUtils.ts";

describe("Admin Users & Roles routing", () => {
  it("resolves #/users and #/roles routes for all roles", () => {
    assert.equal(parseRoute("#/users"), "users");
    assert.equal(parseRoute("#/roles"), "roles");
    assert.equal(canAccessRoute("viewer", "users"), true);
    assert.equal(canAccessRoute("viewer", "roles"), true);
    assert.equal(canAccessRoute("admin", "users"), true);
    assert.equal(canAccessRoute("admin", "roles"), true);
  });
});

describe("MockOpsAPIClient RBAC & Registered Users", () => {
  it("lists built-in roles, creates/deletes custom roles, and protects system roles", async () => {
    const client = new MockOpsAPIClient({ role: "admin" });
    const list = await client.listRoles();
    assert.equal(list.roles.length, 5);
    assert.equal(list.roles[0].id, "owner");

    const vip = await client.createRole({
      id: "vip",
      name: "VIP",
      rank: 50,
      allow: ["speak", "screen_share"],
    });
    assert.equal(vip.id, "vip");
    assert.equal(vip.version, 1);

    await assert.rejects(
      () => client.updateRole("vip", { name: "VIP2" }, 99),
      (err: unknown) => err instanceof OpsAPIError && err.status === 409 && err.code === "version_conflict",
    );

    await assert.rejects(
      () => client.deleteRole("owner", 1),
      (err: unknown) => err instanceof OpsAPIError && err.status === 400 && err.code === "system_role_protected",
    );

    const deleted = await client.deleteRole("vip", 1);
    assert.equal(deleted.deleted, true);
  });

  it("manages per-channel role overrides with version conflict protection", async () => {
    const client = new MockOpsAPIClient({ role: "admin" });
    const saved = await client.putChannelRoleOverrides("root", {
      inherit_parent: true,
      overrides: [{ role_id: "member", inherit_to_children: true, deny: ["speak"] }],
    });
    assert.equal(saved.version, 1);
    assert.equal(saved.overrides.length, 1);

    await assert.rejects(
      () =>
        client.putChannelRoleOverrides(
          "root",
          { inherit_parent: true, overrides: [] },
          99,
        ),
      (err: unknown) => err instanceof OpsAPIError && err.status === 409,
    );
  });

  it("creates, searches, updates, deactivates, and deletes registered users with If-Match", async () => {
    const client = new MockOpsAPIClient({ role: "admin" });
    const created = await client.createUser({
      identity: "dave",
      display_name: "Dave",
      roles: ["member"],
    });
    assert.equal(created.status, "active");

    const found = await client.listUsers({ q: "dave" });
    assert.equal(found.total, 1);

    const deactivated = await client.updateUser(
      created.id,
      { status: "deactivated" },
      created.version,
    );
    assert.equal(deactivated.status, "deactivated");
    assert.equal(deactivated.revoked_sessions, 1);

    await assert.rejects(
      () => client.deleteUser(created.id, 1),
      (err: unknown) => err instanceof OpsAPIError && err.status === 409,
    );

    const deleted = await client.deleteUser(created.id, deactivated.version);
    assert.equal(deleted.deleted, true);
  });

  it("blocks viewer mutations with 403", async () => {
    const viewer = new MockOpsAPIClient({ role: "viewer" });
    await assert.rejects(
      () => viewer.createUser({ identity: "eve" }),
      (err: unknown) => err instanceof OpsAPIError && err.status === 403,
    );
  });
});

describe("HttpOpsAPIClient sends If-Match on RBAC & User mutations", () => {
  it("attaches If-Match header on updateUser and putChannelRoleOverrides", async () => {
    const seenHeaders: Array<{ url: string; method: string; ifMatch: string | null }> = [];
    const fakeFetch: typeof fetch = async (input, init) => {
      const headers = new Headers(init?.headers);
      seenHeaders.push({
        url: String(input),
        method: init?.method ?? "GET",
        ifMatch: headers.get("If-Match"),
      });
      return new Response(JSON.stringify({ ok: true }), {
        status: 200,
        headers: { "Content-Type": "application/json" },
      });
    };

    const client = new HttpOpsAPIClient({
      baseUrl: "http://127.0.0.1:8090",
      bearerToken: "secret-token",
      fetchImpl: fakeFetch,
    });

    await client.updateUser("usr_1", { display_name: "New Name" }, 3);
    await client.putChannelRoleOverrides("root", { overrides: [] }, 2);

    assert.equal(seenHeaders.length, 2);
    assert.equal(seenHeaders[0].method, "PATCH");
    assert.equal(seenHeaders[0].ifMatch, '"3"');
    assert.equal(seenHeaders[1].method, "PUT");
    assert.equal(seenHeaders[1].ifMatch, '"2"');
  });
});
