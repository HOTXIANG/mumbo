#!/usr/bin/env python3
"""Unified AI-Agent full-feature MCP end-to-end test suite for Mumbo.

Zero third-party Python dependencies (stdlib only + ruby YAML loader already
present in repo CI). Exercises:
  1. Contract parity against protocol/mcp.yaml
  2. Live mumbo-server Streamable HTTP /mcp security gates, all tools/resources/
     prompts, E2EE fail-closed invariants, ban/allowlist enforcement, and strict
     secret/JWT redaction
  3. Live mumbo-server --mcp-stdio stdout JSON-RPC purity & roundtrip
  4. Cross-server-to-client E2E against Rust mumbo-client-mcp, Apple
     MumboAppleMCP (auto-skipped off macOS or with --skip-apple), and Web
     MumboWebClientMCPBridge
"""

from __future__ import annotations

import argparse
import json
import os
import platform
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from pathlib import Path
from typing import Any

REPO_ROOT = Path(__file__).resolve().parent.parent

MCP_AUTH_TOKEN = "agent-e2e-token"
ADMIN_BOOTSTRAP_TOKEN = "agent-admin-secret"
LIVEKIT_API_SECRET = "agent-lk-super-secret"
FORBIDDEN_SECRETS = [MCP_AUTH_TOKEN, ADMIN_BOOTSTRAP_TOKEN, LIVEKIT_API_SECRET]


class E2EFailure(AssertionError):
    pass


def assert_true(cond: bool, msg: str) -> None:
    if not cond:
        raise E2EFailure(msg)


def find_free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def load_mcp_contract() -> dict[str, Any]:
    out = subprocess.check_output(
        [
            "ruby",
            "-ryaml",
            "-rjson",
            "-e",
            "puts JSON.generate(YAML.load_file(ARGV[0]))",
            str(REPO_ROOT / "protocol" / "mcp.yaml"),
        ],
        text=True,
    )
    return json.loads(out)


def check_no_secrets(label: str, text: str, extra_secrets: list[str]) -> None:
    for secret in FORBIDDEN_SECRETS + extra_secrets:
        if secret and secret in text:
            raise E2EFailure(f"SECRET LEAK detected in {label}!")


class HttpMcpClient:
    def __init__(self, url: str, auth_token: str | None = None) -> None:
        self.url = url
        self.auth_token = auth_token
        self.session_id: str | None = None
        self.next_id = 1

    def raw_post(
        self,
        body: dict[str, Any] | list[Any],
        *,
        origin: str | None = None,
        include_auth: bool = True,
    ) -> tuple[int, dict[str, str], str]:
        data = json.dumps(body).encode("utf-8")
        headers = {"Content-Type": "application/json", "Accept": "application/json"}
        if include_auth and self.auth_token:
            headers["Authorization"] = f"Bearer {self.auth_token}"
        if self.session_id:
            headers["Mcp-Session-Id"] = self.session_id
        if origin is not None:
            headers["Origin"] = origin
        req = urllib.request.Request(self.url, data=data, headers=headers, method="POST")
        try:
            with urllib.request.urlopen(req, timeout=10) as resp:
                resp_headers = {k.lower(): v for k, v in resp.headers.items()}
                if "mcp-session-id" in resp_headers:
                    self.session_id = resp_headers["mcp-session-id"]
                return resp.status, resp_headers, resp.read().decode("utf-8")
        except urllib.error.HTTPError as exc:
            return (
                exc.code,
                {k.lower(): v for k, v in exc.headers.items()},
                exc.read().decode("utf-8"),
            )

    def raw_delete(self) -> int:
        headers: dict[str, str] = {}
        if self.auth_token:
            headers["Authorization"] = f"Bearer {self.auth_token}"
        if self.session_id:
            headers["Mcp-Session-Id"] = self.session_id
        req = urllib.request.Request(self.url, headers=headers, method="DELETE")
        with urllib.request.urlopen(req, timeout=10) as resp:
            return resp.status

    def rpc(self, method: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
        req_id = self.next_id
        self.next_id += 1
        payload: dict[str, Any] = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            payload["params"] = params
        status, _, raw = self.raw_post(payload)
        assert_true(status == 200, f"HTTP {status} for {method}: {raw}")
        obj = json.loads(raw)
        assert_true("error" not in obj, f"RPC error for {method}: {obj.get('error')}")
        return obj["result"]

    def rpc_expect_error(
        self,
        method: str,
        params: dict[str, Any] | None = None,
        *,
        expected_code: int,
    ) -> dict[str, Any]:
        req_id = self.next_id
        self.next_id += 1
        payload: dict[str, Any] = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            payload["params"] = params
        status, _, raw = self.raw_post(payload)
        assert_true(status == 200, f"HTTP {status} for {method}: {raw}")
        obj = json.loads(raw)
        err = obj.get("error")
        assert_true(isinstance(err, dict), f"Expected RPC error {expected_code} for {method}, got: {obj}")
        assert_true(
            err.get("code") == expected_code,
            f"Expected RPC error code {expected_code} for {method}, got {err}",
        )
        return err

    def call_tool(self, name: str, args: dict[str, Any] | None = None) -> dict[str, Any]:
        return self.rpc("tools/call", {"name": name, "arguments": args or {}})


class StdioMcpClient:
    def __init__(self, cmd: list[str], cwd: Path, env: dict[str, str] | None = None) -> None:
        self.cmd = cmd
        self.proc = subprocess.Popen(
            cmd,
            cwd=str(cwd),
            env=env,
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            bufsize=1,
        )
        self.next_id = 1

    def rpc(self, method: str, params: dict[str, Any] | None = None) -> dict[str, Any]:
        assert self.proc.stdin is not None and self.proc.stdout is not None
        req_id = self.next_id
        self.next_id += 1
        payload: dict[str, Any] = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            payload["params"] = params
        self.proc.stdin.write(json.dumps(payload) + "\n")
        self.proc.stdin.flush()
        line = self.proc.stdout.readline()
        if not line:
            stderr_tail = self.proc.stderr.read() if self.proc.stderr else ""
            raise E2EFailure(
                f"EOF waiting for stdio reply to {method} from {self.cmd}. stderr={stderr_tail!r}"
            )
        obj = json.loads(line)
        assert_true(obj.get("jsonrpc") == "2.0", f"Non-JSON-RPC line: {line!r}")
        assert_true("error" not in obj, f"Stdio RPC error for {method}: {obj.get('error')}")
        return obj["result"]

    def notify(self, method: str, params: dict[str, Any] | None = None) -> None:
        assert self.proc.stdin is not None
        payload: dict[str, Any] = {"jsonrpc": "2.0", "method": method}
        if params is not None:
            payload["params"] = params
        self.proc.stdin.write(json.dumps(payload) + "\n")
        self.proc.stdin.flush()

    def rpc_expect_error(
        self,
        method: str,
        params: dict[str, Any] | None = None,
        *,
        expected_code: int,
    ) -> dict[str, Any]:
        req_id = self.next_id
        self.next_id += 1
        payload: dict[str, Any] = {"jsonrpc": "2.0", "id": req_id, "method": method}
        if params is not None:
            payload["params"] = params
        status, _, raw = self.raw_post(payload)
        assert_true(status == 200, f"HTTP {status} for {method}: {raw}")
        obj = json.loads(raw)
        err = obj.get("error")
        assert_true(isinstance(err, dict), f"Expected RPC error {expected_code} for {method}, got: {obj}")
        assert_true(
            err.get("code") == expected_code,
            f"Expected RPC error code {expected_code} for {method}, got {err}",
        )
        return err

    def call_tool(self, name: str, args: dict[str, Any] | None = None) -> dict[str, Any]:
        return self.rpc("tools/call", {"name": name, "arguments": args or {}})

    def close(self) -> None:
        if self.proc.stdin:
            try:
                self.proc.stdin.close()
            except OSError:
                pass
        try:
            self.proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            self.proc.kill()
            self.proc.wait(timeout=5)


def wait_for_health(port: int, timeout: float = 15.0) -> None:
    deadline = time.time() + timeout
    url = f"http://127.0.0.1:{port}/healthz"
    while time.time() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=1) as resp:
                if resp.status == 200:
                    return
        except Exception:
            time.sleep(0.1)
    raise E2EFailure(f"mumbo-server did not become healthy on port {port} within {timeout}s")


def run_server_fail_closed_suite(contract: dict[str, Any], server_bin: Path) -> dict[str, Any]:
    """Verify default MUMBO_MCP_ADMIN_TOOLS=false (fail-closed) blocks admin/DM tools and resources."""
    port = find_free_port()
    env = os.environ.copy()
    env.pop("MUMBO_MCP_ADMIN_TOOLS", None)
    env.update(
        {
            "MUMBO_LISTEN_ADDR": f"127.0.0.1:{port}",
            "MUMBO_DATA_PATH": "",
            "MUMBO_POLICY_PATH": "",
            "MUMBO_AUDIT_PATH": "",
            "MUMBO_MCP_ENABLED": "true",
            "MUMBO_MCP_PATH": "/mcp",
            "MUMBO_MCP_AUTH_TOKEN": MCP_AUTH_TOKEN,
            "MUMBO_MCP_DEBUG_TOOLS": "true",
            "MUMBO_ADMIN_ENABLED": "true",
            "MUMBO_ADMIN_BOOTSTRAP_TOKEN": ADMIN_BOOTSTRAP_TOKEN,
            "LIVEKIT_URL": "ws://127.0.0.1:7880",
            "LIVEKIT_API_KEY": "devkey",
            "LIVEKIT_API_SECRET": LIVEKIT_API_SECRET,
        }
    )

    proc = subprocess.Popen(
        [str(server_bin)],
        cwd=str(REPO_ROOT / "server"),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    checks = 0
    try:
        wait_for_health(port)
        client = HttpMcpClient(f"http://127.0.0.1:{port}/mcp", auth_token=MCP_AUTH_TOKEN)
        client.rpc(
            "initialize",
            {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "e2e-fail-closed", "version": "1.0"}},
        )
        checks += 1

        expected_core_and_debug = {
            t["name"] for t in contract["server"]["tools"] if not t.get("admin_only")
        }
        admin_tools = {
            t["name"] for t in contract["server"]["tools"] if t.get("admin_only")
        }
        actual_tools = {t["name"] for t in client.rpc("tools/list")["tools"]}
        assert_true(
            actual_tools == expected_core_and_debug,
            f"Fail-closed server tool mismatch! missing={sorted(expected_core_and_debug - actual_tools)} "
            f"extra={sorted(actual_tools - expected_core_and_debug)}",
        )
        assert_true(
            not (actual_tools & admin_tools),
            f"Admin-only tools leaked when MUMBO_MCP_ADMIN_TOOLS is unset: {sorted(actual_tools & admin_tools)}",
        )

        expected_base_res = {
            r["uri"] for r in contract["server"]["resources"] if not r.get("admin_only")
        }
        admin_res = {
            r["uri"] for r in contract["server"]["resources"] if r.get("admin_only")
        }
        actual_res = {r["uri"] for r in client.rpc("resources/list")["resources"]}
        assert_true(
            actual_res == expected_base_res,
            f"Fail-closed server resource mismatch! diff={sorted(actual_res ^ expected_base_res)}",
        )

        expected_prompts = {p["name"] for p in contract["server"]["prompts"]}
        actual_prompts = {p["name"] for p in client.rpc("prompts/list")["prompts"]}
        assert_true(
            actual_prompts == expected_prompts,
            f"Fail-closed server prompt mismatch! diff={sorted(actual_prompts ^ expected_prompts)}",
        )
        checks += 4

        # Every admin-only tool (including DM, RBAC, users, invites, media nodes, retention, live) must return -32601.
        for tool_name in sorted(admin_tools):
            client.rpc_expect_error(
                "tools/call",
                {"name": tool_name, "arguments": {}},
                expected_code=-32601,
            )
            checks += 1

        # Every admin-only resource must be absent and rejected as unknown (-32602 per server.go).
        for uri in sorted(admin_res):
            err = client.rpc_expect_error(
                "resources/read",
                {"uri": uri},
                expected_code=-32602,
            )
            assert_true(
                "unknown resource" in err.get("message", "").lower(),
                f"Unexpected error message for disabled admin resource {uri}: {err}",
            )
            checks += 1

        return {
            "suite": "server_fail_closed",
            "status": "pass",
            "checks": checks,
            "tools_count": len(actual_tools),
            "resources_count": len(actual_res),
            "prompts_count": len(actual_prompts),
        }
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)


def run_server_http_suite(
    contract: dict[str, Any], server_bin: Path
) -> tuple[dict[str, Any], list[dict[str, Any]], str]:
    port = find_free_port()
    env = os.environ.copy()
    env.update(
        {
            "MUMBO_LISTEN_ADDR": f"127.0.0.1:{port}",
            "MUMBO_DATA_PATH": "",
            "MUMBO_POLICY_PATH": "",
            "MUMBO_AUDIT_PATH": "",
            "MUMBO_MCP_ENABLED": "true",
            "MUMBO_MCP_PATH": "/mcp",
            "MUMBO_MCP_AUTH_TOKEN": MCP_AUTH_TOKEN,
            "MUMBO_MCP_ADMIN_TOOLS": "true",
            "MUMBO_MCP_DEBUG_TOOLS": "true",
            "MUMBO_ADMIN_ENABLED": "true",
            "MUMBO_ADMIN_BOOTSTRAP_TOKEN": ADMIN_BOOTSTRAP_TOKEN,
            "LIVEKIT_URL": "ws://127.0.0.1:7880",
            "LIVEKIT_API_KEY": "devkey",
            "LIVEKIT_API_SECRET": LIVEKIT_API_SECRET,
        }
    )

    proc = subprocess.Popen(
        [str(server_bin)],
        cwd=str(REPO_ROOT / "server"),
        env=env,
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        text=True,
    )
    minted_jwts: list[str] = []
    sensitive_values: list[str] = []
    checks = 0
    try:
        wait_for_health(port)
        client = HttpMcpClient(f"http://127.0.0.1:{port}/mcp", auth_token=MCP_AUTH_TOKEN)

        # Security gates: 401 without Bearer, 403 on disallowed Origin.
        status, _, _ = client.raw_post({"jsonrpc": "2.0", "id": 1, "method": "ping"}, include_auth=False)
        assert_true(status == 401, f"Expected 401 without bearer token, got {status}")
        status, _, _ = client.raw_post(
            {"jsonrpc": "2.0", "id": 1, "method": "ping"},
            origin="https://evil.example.com",
        )
        assert_true(status == 403, f"Expected 403 for non-loopback Origin, got {status}")
        checks += 2

        # Initialize + notification 202.
        init = client.rpc(
            "initialize",
            {"protocolVersion": "2025-03-26", "capabilities": {}, "clientInfo": {"name": "e2e-agent", "version": "1.0"}},
        )
        assert_true(init["protocolVersion"] == "2025-03-26", "Unexpected protocolVersion")
        status, _, _ = client.raw_post({"jsonrpc": "2.0", "method": "notifications/initialized"})
        assert_true(status == 202, f"Expected 202 for notification, got {status}")
        checks += 2

        # Contract parity check against protocol/mcp.yaml.
        expected_tools = {t["name"] for t in contract["server"]["tools"]}
        actual_tools = {t["name"] for t in client.rpc("tools/list")["tools"]}
        missing_tools = expected_tools - actual_tools
        extra_tools = actual_tools - expected_tools
        assert_true(
            not missing_tools and not extra_tools,
            f"Server tool parity mismatch! missing={sorted(missing_tools)} extra={sorted(extra_tools)}",
        )

        expected_res = {r["uri"] for r in contract["server"]["resources"]}
        actual_res = {r["uri"] for r in client.rpc("resources/list")["resources"]}
        assert_true(expected_res == actual_res, f"Server resource parity mismatch: {expected_res ^ actual_res}")

        expected_prompts = {p["name"] for p in contract["server"]["prompts"]}
        actual_prompts = {p["name"] for p in client.rpc("prompts/list")["prompts"]}
        assert_true(expected_prompts == actual_prompts, f"Server prompt parity mismatch: {expected_prompts ^ actual_prompts}")
        checks += 3

        # Read-only ops & diagnostics tools.
        for tool_name in [
            "server_info",
            "get_readiness",
            "get_overview",
            "get_redacted_config",
            "get_webhook_diagnostics",
            "get_mcp_diagnostics",
        ]:
            res = client.call_tool(tool_name)
            assert_true(not res.get("isError"), f"{tool_name} failed: {res}")
            check_no_secrets(tool_name, json.dumps(res), minted_jwts)
            checks += 1

        # Channel CRUD with music_hifi & E2EE.
        ch_res = client.call_tool(
            "create_channel",
            {
                "name": "Encrypted Studio",
                "audio_profile": "music_hifi",
                "allow_screen_share": True,
                "allow_video": True,
                "e2ee_enabled": True,
                "e2ee_mode": "sframe_shared_key",
            },
        )
        assert_true(not ch_res.get("isError"), f"create_channel failed: {ch_res}")
        e2ee_ch = ch_res["structuredContent"]
        assert_true(e2ee_ch["audio_profile"] == "music_hifi", "audio_profile mismatch")
        assert_true(e2ee_ch["e2ee_enabled"] is True, "e2ee_enabled mismatch")

        upd_res = client.call_tool("update_channel", {"id": e2ee_ch["id"], "description": "E2E updated"})
        assert_true(not upd_res.get("isError"), f"update_channel failed: {upd_res}")
        assert_true(upd_res["structuredContent"]["description"] == "E2E updated", "description not updated")

        flat = client.call_tool("list_channels", {"format": "flat"})["structuredContent"]["channels"]
        tree = client.call_tool("list_channels", {"format": "tree"})["structuredContent"]["tree"]
        assert_true(len(flat) >= 2 and len(tree) >= 1, "list_channels unexpected")
        got = client.call_tool("get_channel", {"id": e2ee_ch["id"]})
        assert_true(not got.get("isError"), f"get_channel failed: {got}")
        checks += 4

        # E2EE fail-closed checks.
        for name, args, needle in [
            ("mint_privileged_token", {"channel_id": e2ee_ch["id"], "identity": "bot", "agent": True}, "e2ee_incompatible_grant"),
            ("mint_privileged_token", {"channel_id": e2ee_ch["id"], "identity": "rec", "recorder": True}, "e2ee_incompatible_grant"),
            ("start_egress", {"room_name": e2ee_ch["room_name"]}, "e2ee_recording_forbidden"),
            ("create_agent_dispatch", {"channel_id": e2ee_ch["id"], "agent_name": "assistant"}, "e2ee_agent_forbidden"),
        ]:
            r = client.call_tool(name, args)
            assert_true(r.get("isError") and needle in json.dumps(r), f"Expected E2EE denial {needle} for {name}, got {r}")
            checks += 1

        # Policy CRUD & mint_join_token enforcement.
        ban = client.call_tool("create_ban", {"identity": "mallory", "reason": "e2e"})
        assert_true(not ban.get("isError"), f"create_ban failed: {ban}")
        ban_id = ban["structuredContent"]["ban"]["id"]
        assert_true(client.call_tool("get_ban", {"id": ban_id}).get("isError") is None, "get_ban failed")
        assert_true(client.call_tool("update_ban", {"id": ban_id, "reason": "e2e2"}).get("isError") is None, "update_ban failed")
        denied = client.call_tool("mint_join_token", {"channel_id": "root", "identity": "mallory"})
        assert_true(denied.get("isError") and "banned" in json.dumps(denied), f"Expected ban denial: {denied}")
        assert_true(not client.call_tool("list_bans").get("isError"), "list_bans failed")
        assert_true(not client.call_tool("delete_ban", {"id": ban_id}).get("isError"), "delete_ban failed")

        assert_true(not client.call_tool("set_allowlist_mode", {"mode": "enforce"}).get("isError"), "set_allowlist_mode failed")
        denied2 = client.call_tool("mint_join_token", {"channel_id": "root", "identity": "eve"})
        assert_true(denied2.get("isError") and "not_allowlisted" in json.dumps(denied2), f"Expected allowlist denial: {denied2}")
        assert_true(not client.call_tool("upsert_allowlist_entry", {"identity": "alice", "note": "e2e"}).get("isError"), "upsert allowlist failed")
        tok_res = client.call_tool(
            "mint_join_token",
            {"channel_id": e2ee_ch["id"], "identity": "alice", "display_name": "Alice", "attributes": {"role": "tester"}},
        )
        assert_true(not tok_res.get("isError"), f"mint_join_token failed for allowlisted alice: {tok_res}")
        minted_token = tok_res["structuredContent"]["token"]
        minted_jwts.append(minted_token)
        assert_true(tok_res["structuredContent"]["audio_profile"] == "music_hifi", "token response missing audio_profile")
        assert_true(tok_res["structuredContent"]["e2ee_enabled"] is True, "token response missing e2ee_enabled")
        assert_true(not client.call_tool("delete_allowlist_entry", {"identity": "alice"}).get("isError"), "delete allowlist failed")
        assert_true(not client.call_tool("set_allowlist_mode", {"mode": "off"}).get("isError"), "disable allowlist failed")
        checks += 6

        # Simulated webhooks, presence, rooms, events, audit.
        for ev in [
            {"event": "room_started", "room_name": e2ee_ch["room_name"]},
            {"event": "participant_joined", "room_name": e2ee_ch["room_name"], "participant_identity": "alice", "participant_name": "Alice"},
        ]:
            assert_true(not client.call_tool("simulate_webhook", ev).get("isError"), f"simulate_webhook failed: {ev}")
        assert_true("alice" in json.dumps(client.call_tool("list_presence")), "alice missing from list_presence")
        assert_true(not client.call_tool("list_rooms").get("isError"), "list_rooms failed")
        assert_true("alice" in json.dumps(client.call_tool("list_room_participants", {"room_name": e2ee_ch["room_name"]})), "alice missing from room participants")
        assert_true(not client.call_tool("simulate_webhook", {"event": "participant_left", "room_name": e2ee_ch["room_name"], "participant_identity": "alice"}).get("isError"), "participant_left failed")
        assert_true(not client.call_tool("simulate_webhook", {"event": "room_finished", "room_name": e2ee_ch["room_name"]}).get("isError"), "room_finished failed")
        checks += 4

        # Messaging / Tree Broadcast / Read Cursors / Typing / Public Status / DM lifecycle.
        dm_body_sentinel = "e2e-private-dm-body-sentinel-9f1c"
        dm_edited_sentinel = "e2e-private-dm-edited-sentinel-7a2e"
        dm_query_sentinel = "e2e-private-dm-search-sentinel-4b8d"
        sensitive_values.extend([dm_body_sentinel, dm_edited_sentinel, dm_query_sentinel])

        bcast_uuid = "11111111-2222-3333-4444-555555555555"
        bcast = client.call_tool(
            "broadcast_tree_message",
            {
                "channel_id": "root",
                "client_msg_id": bcast_uuid,
                "sender_identity": "alice",
                "sender_display_name": "Alice",
                "body": "E2E tree broadcast message",
                "format": "plain",
                "mention_all": True,
            },
        )
        assert_true(not bcast.get("isError"), f"broadcast_tree_message failed: {bcast}")
        bcast_sc = bcast["structuredContent"]
        assert_true(bcast_sc["count"] >= 2 and bcast_sc["deduplicated"] is False, f"unexpected broadcast result: {bcast_sc}")
        bcast_dup = client.call_tool(
            "broadcast_tree_message",
            {
                "channel_id": "root",
                "client_msg_id": bcast_uuid,
                "sender_identity": "alice",
                "body": "E2E tree broadcast message",
            },
        )
        assert_true(bcast_dup["structuredContent"]["deduplicated"] is True, "broadcast_tree_message not idempotent")

        root_msg_id = next(m["id"] for m in bcast_sc["messages"] if m["channel_id"] == "root")
        assert_true(not client.call_tool("set_channel_read_cursor", {"channel_id": "root", "identity": "bob", "last_read_message_id": root_msg_id}).get("isError"), "set_channel_read_cursor failed")
        rc = client.call_tool("get_channel_read_cursor", {"channel_id": "root", "identity": "bob"})
        assert_true(not rc.get("isError") and rc["structuredContent"]["last_read_message_id"] == root_msg_id, f"get_channel_read_cursor mismatch: {rc}")
        rcs = client.call_tool("list_channel_read_cursors", {"channel_id": "root"})
        assert_true(not rcs.get("isError") and rcs["structuredContent"]["total_readers"] >= 1, f"list_channel_read_cursors mismatch: {rcs}")

        typ_on = client.call_tool("set_channel_typing", {"channel_id": "root", "identity": "alice", "is_typing": True})
        assert_true(not typ_on.get("isError"), f"set_channel_typing on failed: {typ_on}")
        typ_off = client.call_tool("set_channel_typing", {"channel_id": "root", "identity": "alice", "is_typing": False})
        assert_true(not typ_off.get("isError"), f"set_channel_typing off failed: {typ_off}")

        pub_status = client.call_tool("get_public_status")
        assert_true(not pub_status.get("isError") and pub_status["structuredContent"].get("status") == "ok", f"get_public_status failed: {pub_status}")

        dm_send = client.call_tool(
            "send_direct_message",
            {
                "client_msg_id": "aaaaaaaa-bbbb-cccc-dddd-eeeeeeeeeeee",
                "sender_identity": "alice",
                "recipient_identity": "bob",
                "body": dm_body_sentinel,
                "format": "plain",
            },
        )
        assert_true(not dm_send.get("isError"), f"send_direct_message failed: {dm_send}")
        dm_msg_id = dm_send["structuredContent"]["message"]["id"]
        dm_convs = client.call_tool("list_direct_conversations", {"identity": "alice"})
        assert_true(not dm_convs.get("isError") and dm_convs["structuredContent"]["count"] >= 1, f"list_direct_conversations failed: {dm_convs}")
        dm_list = client.call_tool("list_direct_messages", {"identity_a": "alice", "identity_b": "bob"})
        assert_true(not dm_list.get("isError") and dm_body_sentinel in json.dumps(dm_list), f"list_direct_messages mismatch: {dm_list}")
        dm_search = client.call_tool("search_direct_messages", {"identity_a": "alice", "identity_b": "bob", "q": dm_query_sentinel})
        assert_true(not dm_search.get("isError"), f"search_direct_messages failed: {dm_search}")
        dm_edit = client.call_tool("update_direct_message", {"identity_a": "alice", "identity_b": "bob", "message_id": dm_msg_id, "body": dm_edited_sentinel})
        assert_true(not dm_edit.get("isError"), f"update_direct_message failed: {dm_edit}")
        dm_react_add = client.call_tool("add_direct_reaction", {"identity_a": "alice", "identity_b": "bob", "message_id": dm_msg_id, "identity": "bob", "emoji": "👍"})
        assert_true(not dm_react_add.get("isError"), f"add_direct_reaction failed: {dm_react_add}")
        dm_react_rm = client.call_tool("remove_direct_reaction", {"identity_a": "alice", "identity_b": "bob", "message_id": dm_msg_id, "identity": "bob", "emoji": "👍"})
        assert_true(not dm_react_rm.get("isError"), f"remove_direct_reaction failed: {dm_react_rm}")
        assert_true(not client.call_tool("set_direct_read_cursor", {"identity": "bob", "peer_identity": "alice", "last_read_message_id": dm_msg_id}).get("isError"), "set_direct_read_cursor failed")
        assert_true(not client.call_tool("get_direct_read_cursor", {"identity": "bob", "peer_identity": "alice"}).get("isError"), "get_direct_read_cursor failed")
        assert_true(not client.call_tool("set_direct_typing", {"sender_identity": "alice", "peer_identity": "bob", "is_typing": True}).get("isError"), "set_direct_typing on failed")
        assert_true(not client.call_tool("set_direct_typing", {"sender_identity": "alice", "peer_identity": "bob", "is_typing": False}).get("isError"), "set_direct_typing off failed")
        assert_true(not client.call_tool("delete_direct_message", {"identity_a": "alice", "identity_b": "bob", "message_id": dm_msg_id}).get("isError"), "delete_direct_message failed")
        checks += 12

        # Identity / RBAC / Users / Profiles / Invites lifecycle + redaction sentinels.
        old_bio_sentinel = "e2e-old-bio-secret-sentinel-3c9a"
        sensitive_values.append(old_bio_sentinel)

        auth_status = client.call_tool("get_auth_status")
        assert_true(not auth_status.get("isError") and "mode" in auth_status["structuredContent"], f"get_auth_status failed: {auth_status}")

        assert_true(not client.call_tool("list_roles").get("isError"), "list_roles failed")
        created_role = client.call_tool(
            "create_role",
            {"id": "e2e_mod", "name": "E2E Moderator", "rank": 50, "allow": ["enter", "speak"]},
        )
        assert_true(not created_role.get("isError"), f"create_role failed: {created_role}")
        assert_true(not client.call_tool("get_role", {"role_id": "e2e_mod"}).get("isError"), "get_role failed")
        assert_true(not client.call_tool("update_role", {"role_id": "e2e_mod", "name": "E2E Mod v2"}).get("isError"), "update_role failed")
        assert_true(not client.call_tool("get_channel_role_overrides", {"channel_id": "root"}).get("isError"), "get_channel_role_overrides failed")
        assert_true(
            not client.call_tool(
                "set_channel_role_overrides",
                {"channel_id": "root", "inherit_parent": True, "overrides": [{"role_id": "e2e_mod", "allow": ["speak"]}]},
            ).get("isError"),
            "set_channel_role_overrides failed",
        )
        assert_true(
            not client.call_tool(
                "set_channel_role_overrides",
                {"channel_id": "root", "inherit_parent": True, "overrides": []},
            ).get("isError"),
            "clear set_channel_role_overrides failed",
        )

        created_user = client.call_tool(
            "create_user",
            {"identity": "e2e-member", "display_name": "E2E Member", "roles": ["e2e_mod"]},
        )
        assert_true(not created_user.get("isError"), f"create_user failed: {created_user}")
        e2e_user_id = created_user["structuredContent"]["id"]
        assert_true(not client.call_tool("list_users", {"search": "e2e-member"}).get("isError"), "list_users failed")
        assert_true(not client.call_tool("get_user", {"user_id": e2e_user_id}).get("isError"), "get_user failed")
        assert_true(not client.call_tool("update_user", {"user_id": e2e_user_id, "display_name": "E2E Member 2"}).get("isError"), "update_user failed")

        upd_prof = client.call_tool("update_user_profile", {"user_id": e2e_user_id, "display_name": "E2E Member 2", "bio": old_bio_sentinel})
        assert_true(not upd_prof.get("isError"), f"update_user_profile failed: {upd_prof}")
        got_prof = client.call_tool("get_user_profile", {"user_id": e2e_user_id})
        assert_true(not got_prof.get("isError") and got_prof["structuredContent"]["bio"] == old_bio_sentinel, f"get_user_profile mismatch: {got_prof}")
        rst_bio = client.call_tool("reset_user_bio", {"user_id": e2e_user_id, "reason": "e2e redaction check"})
        assert_true(not rst_bio.get("isError") and rst_bio["structuredContent"]["had_bio"] is True, f"reset_user_bio failed: {rst_bio}")
        check_no_secrets("reset_user_bio", json.dumps(rst_bio), [old_bio_sentinel])

        assert_true(not client.call_tool("delete_user", {"user_id": e2e_user_id, "reason": "e2e cleanup"}).get("isError"), "delete_user failed")
        assert_true(not client.call_tool("delete_role", {"role_id": "e2e_mod"}).get("isError"), "delete_role failed")

        inv_created = client.call_tool("create_invite", {"label": "E2E Invite", "max_uses": 2, "channel_id": "root"})
        assert_true(not inv_created.get("isError"), f"create_invite failed: {inv_created}")
        inv_code = inv_created["structuredContent"]["code"]
        inv_id = inv_created["structuredContent"]["invite"]["id"]
        assert_true(bool(inv_code), "create_invite returned empty plaintext code")
        sensitive_values.append(inv_code)
        inv_list = client.call_tool("list_invites")
        assert_true(not inv_list.get("isError"), f"list_invites failed: {inv_list}")
        check_no_secrets("list_invites", json.dumps(inv_list), [inv_code])
        inv_get = client.call_tool("get_invite", {"invite_id": inv_id})
        assert_true(not inv_get.get("isError"), f"get_invite failed: {inv_get}")
        check_no_secrets("get_invite", json.dumps(inv_get), [inv_code])
        assert_true(not client.call_tool("update_invite", {"invite_id": inv_id, "label": "E2E Invite v2"}).get("isError"), "update_invite failed")
        assert_true(not client.call_tool("revoke_invite", {"invite_id": inv_id}).get("isError"), "revoke_invite failed")
        assert_true(not client.call_tool("delete_invite", {"invite_id": inv_id}).get("isError"), "delete_invite failed")
        checks += 15

        # Ops / Token Refresh / Live / Attachment & Retention tools.
        refreshed = client.call_tool(
            "refresh_join_token",
            {"channel_id": e2ee_ch["id"], "identity": "alice", "previous_token": minted_token},
        )
        assert_true(not refreshed.get("isError"), f"refresh_join_token failed: {refreshed}")
        refreshed_jwt = refreshed["structuredContent"]["token"]
        minted_jwts.append(refreshed_jwt)

        ch_live = client.call_tool("get_channel_live", {"channel_id": e2ee_ch["id"]})
        assert_true(not ch_live.get("isError"), f"get_channel_live failed: {ch_live}")
        assert_true("stream_key" not in json.dumps(ch_live), "get_channel_live leaked stream_key")
        all_live = client.call_tool("list_live_sessions")
        assert_true(not all_live.get("isError"), f"list_live_sessions failed: {all_live}")
        assert_true("stream_key" not in json.dumps(all_live), "list_live_sessions leaked stream_key")
        p_stats = client.call_tool("get_participant_stats", {"room_name": e2ee_ch["room_name"], "identity": "alice"})
        assert_true(
            p_stats.get("isError") is True
            and any(k in json.dumps(p_stats) for k in ("livekit_unavailable", "livekit_error", "participant_not_found")),
            f"unexpected get_participant_stats response without live SFU: {p_stats}",
        )
        att_stats = client.call_tool("get_attachment_stats")
        assert_true(not att_stats.get("isError"), f"get_attachment_stats failed: {att_stats}")
        ret_pol = client.call_tool("get_retention_policy")
        assert_true(not ret_pol.get("isError"), f"get_retention_policy failed: {ret_pol}")
        orig_msg_ttl = ret_pol["structuredContent"].get("message_retention_seconds", 86400)
        ret_upd = client.call_tool("update_retention_policy", {"message_retention_seconds": orig_msg_ttl})
        assert_true(not ret_upd.get("isError"), f"update_retention_policy failed: {ret_upd}")
        ret_sweep = client.call_tool("run_retention_sweep")
        assert_true(not ret_sweep.get("isError"), f"run_retention_sweep failed: {ret_sweep}")
        checks += 8

        # Strict secret, JWT, invite code, DM body/query, and old bio redaction scan across logs, audit, config, overview, and ALL 13 resources.
        all_redacted_targets = minted_jwts + sensitive_values
        for tool_name in ["list_events", "list_audit_log", "get_redacted_config", "get_overview"]:
            res = client.call_tool(tool_name)
            check_no_secrets(tool_name, json.dumps(res), all_redacted_targets)
        for uri in sorted(expected_res):
            rr = client.rpc("resources/read", {"uri": uri})
            check_no_secrets(f"resource:{uri}", json.dumps(rr), all_redacted_targets)
            checks += 1
        for pname in sorted(expected_prompts):
            pr = client.rpc("prompts/get", {"name": pname})
            assert_true(len(pr.get("messages", [])) > 0, f"Empty prompt messages for {pname}")
            checks += 1

        # Cleanup channel + reset + DELETE /mcp.
        assert_true(not client.call_tool("delete_channel", {"id": e2ee_ch["id"]}).get("isError"), "delete_channel failed")
        assert_true(not client.call_tool("reset_dev_state").get("isError"), "reset_dev_state failed")
        assert_true(client.raw_delete() == 204, "Expected 204 on DELETE /mcp")
        checks += 3

        return (
            {
                "suite": "server_http",
                "status": "pass",
                "checks": checks,
                "tools_count": len(actual_tools),
                "resources_count": len(actual_res),
                "prompts_count": len(actual_prompts),
            },
            flat,
            minted_token,
        )
    finally:
        proc.terminate()
        try:
            proc.wait(timeout=5)
        except subprocess.TimeoutExpired:
            proc.kill()
            proc.wait(timeout=5)


def run_server_stdio_suite(contract: dict[str, Any], server_bin: Path) -> dict[str, Any]:
    env = os.environ.copy()
    env.update(
        {
            "MUMBO_DATA_PATH": "",
            "MUMBO_MCP_ADMIN_TOOLS": "true",
            "MUMBO_MCP_DEBUG_TOOLS": "true",
            "LIVEKIT_API_SECRET": LIVEKIT_API_SECRET,
        }
    )
    cli = StdioMcpClient([str(server_bin), "--mcp-stdio"], cwd=REPO_ROOT / "server", env=env)
    try:
        init = cli.rpc("initialize", {"protocolVersion": "2025-03-26"})
        assert_true(init["serverInfo"]["name"] == "mumbo-server", "Unexpected stdio server name")
        expected_tools = {t["name"] for t in contract["server"]["tools"]}
        actual_tools = {t["name"] for t in cli.rpc("tools/list")["tools"]}
        assert_true(
            actual_tools == expected_tools,
            f"Stdio server tool mismatch: missing={sorted(expected_tools - actual_tools)} extra={sorted(actual_tools - expected_tools)}",
        )
        expected_res = {r["uri"] for r in contract["server"]["resources"]}
        actual_res = {r["uri"] for r in cli.rpc("resources/list")["resources"]}
        assert_true(actual_res == expected_res, f"Stdio server resource mismatch: {actual_res ^ expected_res}")
        expected_prompts = {p["name"] for p in contract["server"]["prompts"]}
        actual_prompts = {p["name"] for p in cli.rpc("prompts/list")["prompts"]}
        assert_true(actual_prompts == expected_prompts, f"Stdio server prompt mismatch: {actual_prompts ^ expected_prompts}")
        ch = cli.call_tool("create_channel", {"name": "Stdio Room"})["structuredContent"]
        tok = cli.call_tool("mint_join_token", {"channel_id": ch["id"], "identity": "stdio-user"})["structuredContent"]["token"]
        ev = cli.call_tool("list_events")
        check_no_secrets("server_stdio:list_events", json.dumps(ev), [tok])
        return {"suite": "server_stdio", "status": "pass", "checks": 7, "tools_count": len(actual_tools)}
    finally:
        cli.close()


def run_client_battery(
    label: str,
    cli: StdioMcpClient,
    contract: dict[str, Any],
    channels: list[dict[str, Any]],
    minted_token: str,
) -> dict[str, Any]:
    checks = 0
    try:
        init = cli.rpc("initialize", {"protocolVersion": "2025-03-26"})
        assert_true(init["protocolVersion"] == "2025-03-26", f"{label}: bad protocolVersion")
        cli.notify("notifications/initialized")

        expected_tools = {t["name"] for t in contract["client"]["tools"]}
        actual_tools = {t["name"] for t in cli.rpc("tools/list")["tools"]}
        assert_true(
            expected_tools == actual_tools,
            f"{label}: client tool parity mismatch! missing={sorted(expected_tools - actual_tools)} "
            f"extra={sorted(actual_tools - expected_tools)}",
        )

        expected_res = {r["uri"] for r in contract["client"]["resources"]}
        actual_res = {r["uri"] for r in cli.rpc("resources/list")["resources"]}
        assert_true(
            expected_res == actual_res,
            f"{label}: client resource parity mismatch! missing={sorted(expected_res - actual_res)} "
            f"extra={sorted(actual_res - expected_res)}",
        )

        expected_prompts = {p["name"] for p in contract["client"]["prompts"]}
        actual_prompts = {p["name"] for p in cli.rpc("prompts/list")["prompts"]}
        assert_true(
            expected_prompts == actual_prompts,
            f"{label}: client prompt parity mismatch! diff={sorted(expected_prompts ^ actual_prompts)}",
        )
        checks += 3

        # Verify presentation_kind / is_enterable calculation and non-enterable category_folder rejection.
        v2_channels = list(channels) + [
            {
                "id": "cat-folder",
                "parent_id": None,
                "name": "Voice Categories",
                "room_name": "mumbo-ch-cat-folder",
                "position": 10,
                "my_permissions": {"enter": False},
            },
            {
                "id": "cat-child",
                "parent_id": "cat-folder",
                "name": "Locked Child",
                "room_name": "mumbo-ch-cat-child",
                "position": 0,
                "has_password": True,
                "my_permissions": {"enter": True},
            },
            {
                "id": "restricted-leaf",
                "parent_id": None,
                "name": "Staff Only",
                "room_name": "mumbo-ch-restricted-leaf",
                "position": 11,
                "my_permissions": {"enter": False},
            },
        ]
        target_ch = channels[0]["id"]
        target_room = channels[0]["room_name"]
        assert_true(not cli.call_tool("client_sync_channels", {"channels": v2_channels}).get("isError"), f"{label}: sync failed")
        tree_res = cli.call_tool("client_get_channel_tree")
        assert_true(not tree_res.get("isError"), f"{label}: tree failed")
        nodes_by_id: dict[str, dict[str, Any]] = {}

        def collect_nodes(nodes: list[dict[str, Any]]) -> None:
            for n in nodes:
                node_id = n["channel"]["id"] if isinstance(n.get("channel"), dict) else n["id"]
                nodes_by_id[node_id] = n
                collect_nodes(n.get("children", []))

        collect_nodes(tree_res["structuredContent"]["tree"])
        assert_true(nodes_by_id["cat-folder"]["presentation_kind"] == "category_folder" and nodes_by_id["cat-folder"]["is_enterable"] is False, f"{label}: category_folder mismatch: {nodes_by_id['cat-folder']}")
        assert_true(nodes_by_id["cat-child"]["presentation_kind"] == "password_channel" and nodes_by_id["cat-child"]["is_enterable"] is True, f"{label}: password_channel mismatch: {nodes_by_id['cat-child']}")
        assert_true(nodes_by_id["restricted-leaf"]["presentation_kind"] == "restricted_channel" and nodes_by_id["restricted-leaf"]["is_enterable"] is False, f"{label}: restricted_channel mismatch: {nodes_by_id['restricted-leaf']}")

        blocked_conn = cli.call_tool(
            "client_connect",
            {
                "channel_id": "cat-folder",
                "room_name": "mumbo-ch-cat-folder",
                "url": "ws://127.0.0.1:7880",
                "token": minted_token,
                "identity": "alice",
            },
        )
        assert_true(blocked_conn.get("isError") is True and "not enterable" in json.dumps(blocked_conn).lower(), f"{label}: expected category_folder connect rejection, got {blocked_conn}")

        assert_true(not cli.call_tool("client_select_channel", {"channel_id": target_ch}).get("isError"), f"{label}: select failed")
        conn = cli.call_tool(
            "client_connect",
            {
                "channel_id": target_ch,
                "room_name": target_room,
                "url": "ws://127.0.0.1:7880",
                "token": minted_token,
                "identity": "alice",
            },
        )
        assert_true(conn["structuredContent"]["connection_state"]["status"] == "connected", f"{label}: connect failed")
        checks += 6

        ptt = cli.call_tool("client_set_transmit_mode", {"transmit_mode": "ptt", "transmitting": True})
        assert_true(ptt["structuredContent"]["is_transmitting"] is True, f"{label}: ptt failed")
        assert_true(not cli.call_tool("client_send_chat", {"channel_id": target_ch, "text": "hello e2e", "transport_mode": "text_stream"}).get("isError"), f"{label}: send_chat failed")
        chat = cli.call_tool("client_list_chat", {"channel_id": target_ch})
        assert_true(chat["structuredContent"]["count"] == 1, f"{label}: list_chat mismatch")

        audio = cli.call_tool("client_set_audio_state", {"muted": False, "deafened": True})
        assert_true(audio["structuredContent"]["is_deafened"] is True and audio["structuredContent"]["is_muted"] is True, f"{label}: deafen=>mute invariant violated")

        assert_true(not cli.call_tool("client_simulate_participant", {"action": "upsert", "id": "bob", "display_name": "Bob", "channel_id": target_ch, "talking_state": "talking"}).get("isError"), f"{label}: upsert bob failed")
        assert_true(cli.call_tool("client_list_participants", {"channel_id": target_ch})["structuredContent"]["count"] == 1, f"{label}: list_participants mismatch")
        pa = cli.call_tool("client_set_participant_audio", {"participant_id": "bob", "local_muted": True, "local_volume": 4.2})
        assert_true(pa["structuredContent"]["local_volume"] == 2.0 and pa["structuredContent"]["local_muted"] is True, f"{label}: volume clamp failed")

        devs = cli.call_tool("client_list_audio_devices")["structuredContent"]
        assert_true(len(devs["input_devices"]) >= 1 and len(devs["output_devices"]) >= 1, f"{label}: devices empty")
        assert_true(not cli.call_tool("client_select_audio_device", {"kind": "input", "device_id": devs["input_devices"][0]["id"]}).get("isError"), f"{label}: select device failed")

        assert_true(cli.call_tool("client_manage_bookmarks", {"action": "add", "id": "e2e-bm", "base_url": "http://127.0.0.1:8080", "identity": "alice"})["structuredContent"]["count"] == 1, f"{label}: bookmark add failed")
        assert_true(cli.call_tool("client_manage_bookmarks", {"action": "list"})["structuredContent"]["count"] == 1, f"{label}: bookmark list failed")
        assert_true(cli.call_tool("client_manage_bookmarks", {"action": "remove", "id": "e2e-bm"})["structuredContent"]["removed"] is True, f"{label}: bookmark remove failed")

        bad_rpc = cli.call_tool("client_simulate_rpc", {"method": "lk.rpc.reserved", "payload": "{}"})
        assert_true(bad_rpc.get("isError") is True, f"{label}: expected lk.rpc rejection")
        ok_rpc = cli.call_tool("client_simulate_rpc", {"method": "mumbo.rpc.ping", "payload": "{}"})
        assert_true(ok_rpc["structuredContent"]["accepted"] is True, f"{label}: expected mumbo.rpc.ping accepted")

        assert_true(not cli.call_tool("get_media_qos").get("isError"), f"{label}: get_media_qos failed")
        audio_health = cli.call_tool("get_audio_health")
        assert_true(not audio_health.get("isError"), f"{label}: get_audio_health failed")
        ah_sc = audio_health["structuredContent"]
        assert_true(ah_sc["watchdog"]["stall_threshold_ms"] == 5000, f"{label}: unexpected stall_threshold_ms")
        assert_true(len(ah_sc["latency"]["input"]["buckets"]) == 32, f"{label}: expected 32 input latency buckets")
        assert_true(len(ah_sc["latency"]["output"]["buckets"]) == 32, f"{label}: expected 32 output latency buckets")
        check_no_secrets(f"{label}:get_audio_health", json.dumps(audio_health), [minted_token, "127.0.0.1"])

        diag_logs = cli.call_tool("query_diagnostics_logs", {"level": "info", "category": "audio", "limit": 9999})
        assert_true(not diag_logs.get("isError"), f"{label}: query_diagnostics_logs failed")
        dl_sc = diag_logs["structuredContent"]
        assert_true(dl_sc["filters"]["limit"] == 256, f"{label}: expected limit clamped to 256")
        assert_true(dl_sc["count"] >= 1, f"{label}: expected >= 1 audio diagnostics log entry")
        check_no_secrets(f"{label}:query_diagnostics_logs", json.dumps(diag_logs), [minted_token, "127.0.0.1", "password", "secret"])

        bad_diag = cli.call_tool("query_diagnostics_logs", {"level": "invalid"})
        assert_true(bad_diag.get("isError") is True, f"{label}: expected invalid level error")

        # --- Canonical Client MCP v2 battery (all 14 new tools + unread/mention + redaction) ---
        client_dm_sentinel = f"{label}-private-dm-sentinel-8e1f"
        client_dm_edit_sentinel = f"{label}-edited-dm-sentinel-2d4c"

        # Unread & mention increment on non-selected channel.
        other_ch = channels[1]["id"] if len(channels) > 1 else "cat-child"
        ch_send_other = cli.call_tool(
            "client_send_chat",
            {
                "channel_id": other_ch,
                "text": "ping @alice",
                "sender": "bob",
                "transport_mode": "text_stream",
                "mention_all": True,
                "mention_identities": ["alice"],
            },
        )
        assert_true(not ch_send_other.get("isError"), f"{label}: client_send_chat mention failed: {ch_send_other}")
        other_msg = ch_send_other["structuredContent"]
        assert_true(other_msg["scope"] == "channel" and other_msg["deleted"] is False, f"{label}: channel chat missing v2 fields: {other_msg}")
        other_msg_id = other_msg["id"]

        # Edit, react, type, unread summary, mark read, delete on channel scope.
        ch_edit = cli.call_tool("client_edit_message", {"scope": "channel", "channel_id": other_ch, "message_id": other_msg_id, "text": "ping @alice edited"})
        assert_true(not ch_edit.get("isError") and ch_edit["structuredContent"]["message"]["edited_at_ms"] is not None, f"{label}: channel edit failed: {ch_edit}")
        ch_react = cli.call_tool("client_toggle_reaction", {"scope": "channel", "channel_id": other_ch, "message_id": other_msg_id, "emoji": "🔥", "action": "add"})
        assert_true(not ch_react.get("isError") and len(ch_react["structuredContent"]["reactions"]) == 1, f"{label}: channel react add failed: {ch_react}")
        bad_emoji = cli.call_tool("client_toggle_reaction", {"scope": "channel", "channel_id": other_ch, "message_id": other_msg_id, "emoji": "a/b", "action": "add"})
        assert_true(bad_emoji.get("isError") is True, f"{label}: expected invalid emoji slash rejection")
        ch_react_rm = cli.call_tool("client_toggle_reaction", {"scope": "channel", "channel_id": other_ch, "message_id": other_msg_id, "emoji": "🔥", "action": "remove"})
        assert_true(not ch_react_rm.get("isError") and len(ch_react_rm["structuredContent"]["reactions"]) == 0, f"{label}: channel react remove failed: {ch_react_rm}")
        ch_typ = cli.call_tool("client_set_typing", {"scope": "channel", "target_id": other_ch, "is_typing": True})
        assert_true(not ch_typ.get("isError") and "alice" in ch_typ["structuredContent"]["active_typers"], f"{label}: channel typing failed: {ch_typ}")
        assert_true(not cli.call_tool("client_set_typing", {"scope": "channel", "target_id": other_ch, "is_typing": False}).get("isError"), f"{label}: channel typing clear failed")

        unread_before = cli.call_tool("client_get_unread_summary")["structuredContent"]
        assert_true(unread_before["total_unread_count"] >= 1 and unread_before["total_unread_mention_count"] >= 1, f"{label}: expected unread+mention >= 1, got {unread_before}")
        ch_read = cli.call_tool("client_mark_read", {"scope": "channel", "target_id": other_ch, "last_read_message_id": str(other_msg_id)})
        assert_true(not ch_read.get("isError") and ch_read["structuredContent"]["unread_count"] == 0, f"{label}: channel mark_read failed: {ch_read}")
        ch_del = cli.call_tool("client_delete_message", {"scope": "channel", "channel_id": other_ch, "message_id": other_msg_id})
        assert_true(not ch_del.get("isError") and ch_del["structuredContent"]["deleted"] is True and ch_del["structuredContent"]["message"]["text"] == "", f"{label}: channel delete failed: {ch_del}")

        # DM send/list/edit/react/typing/mark_read/delete.
        dm_sent = cli.call_tool("client_send_dm", {"peer_identity": "bob", "text": client_dm_sentinel})
        assert_true(not dm_sent.get("isError") and dm_sent["structuredContent"]["dm_count"] >= 1, f"{label}: client_send_dm failed: {dm_sent}")
        dm_id = dm_sent["structuredContent"]["message"]["id"]
        assert_true(cli.call_tool("client_send_dm", {"peer_identity": "", "text": "x"}).get("isError") is True, f"{label}: empty peer_identity should error")
        dms_sum = cli.call_tool("client_list_dms")["structuredContent"]
        assert_true(dms_sum["count"] >= 1, f"{label}: client_list_dms summary empty")
        dms_peer = cli.call_tool("client_list_dms", {"peer_identity": "bob"})["structuredContent"]
        assert_true(dms_peer["count"] == 1, f"{label}: client_list_dms peer mismatch: {dms_peer}")
        dm_ed = cli.call_tool("client_edit_message", {"scope": "direct", "peer_identity": "bob", "message_id": dm_id, "text": client_dm_edit_sentinel})
        assert_true(not dm_ed.get("isError") and dm_ed["structuredContent"]["message"]["text"] == client_dm_edit_sentinel, f"{label}: dm edit failed: {dm_ed}")
        dm_rx = cli.call_tool("client_toggle_reaction", {"scope": "direct", "peer_identity": "bob", "message_id": dm_id, "emoji": "👍", "action": "add"})
        assert_true(not dm_rx.get("isError") and len(dm_rx["structuredContent"]["reactions"]) == 1, f"{label}: dm reaction failed: {dm_rx}")
        assert_true(not cli.call_tool("client_set_typing", {"scope": "direct", "target_id": "bob", "is_typing": True}).get("isError"), f"{label}: dm typing failed")
        assert_true(not cli.call_tool("client_set_typing", {"scope": "direct", "target_id": "bob", "is_typing": False}).get("isError"), f"{label}: dm typing clear failed")
        assert_true(not cli.call_tool("client_mark_read", {"scope": "direct", "target_id": "bob", "last_read_message_id": str(dm_id)}).get("isError"), f"{label}: dm mark_read failed")
        dm_del = cli.call_tool("client_delete_message", {"scope": "direct", "peer_identity": "bob", "message_id": dm_id})
        assert_true(not dm_del.get("isError") and dm_del["structuredContent"]["deleted"] is True, f"{label}: dm delete failed: {dm_del}")

        # Social relations & channel preferences.
        soc = cli.call_tool("client_set_social_relation", {"identity": "bob", "is_friend": True, "is_ignored": False, "alias": "Bobby", "note": "teammate"})
        assert_true(not soc.get("isError") and soc["structuredContent"]["is_friend"] is True, f"{label}: client_set_social_relation failed: {soc}")
        ch_pref = cli.call_tool("client_set_channel_preference", {"channel_id": target_ch, "pinned": True, "hidden": False, "show_hidden_channels": True})
        assert_true(not ch_pref.get("isError") and target_ch in ch_pref["structuredContent"]["pinned_channel_ids"], f"{label}: client_set_channel_preference failed: {ch_pref}")

        # Voice AI get/set.
        vai_def = cli.call_tool("client_get_voice_ai")["structuredContent"]
        assert_true(vai_def["tier"] == "off" and vai_def["runtime_active"] is False, f"{label}: unexpected default Voice AI: {vai_def}")
        vai_set = cli.call_tool("client_set_voice_ai", {"tier": "enhanced", "bvc_level": "medium", "aec_mode": "software_aec3", "rnnoise_enabled": True, "priority_ducking_enabled": True, "duck_factor": 1.5, "tts_enabled": True})
        assert_true(not vai_set.get("isError"), f"{label}: client_set_voice_ai failed: {vai_set}")
        vai_sc = vai_set["structuredContent"]
        assert_true(vai_sc["tier"] == "enhanced" and vai_sc["runtime_active"] is True and vai_sc["duck_factor"] == 1.0, f"{label}: Voice AI clamp/active mismatch: {vai_sc}")

        # Loopback.
        lb = cli.call_tool("client_set_loopback", {"mode": "local", "gain": 3.0})
        assert_true(not lb.get("isError"), f"{label}: client_set_loopback failed: {lb}")
        lb_sc = lb["structuredContent"]
        assert_true(lb_sc["mode"] == "local" and lb_sc["is_active"] is True and lb_sc["gain"] == 2.0 and lb_sc["output_muted"] is True, f"{label}: loopback invariant mismatch: {lb_sc}")

        # Live Stage.
        ls_up = cli.call_tool(
            "client_set_live_stage",
            {
                "layout_mode": "spotlight",
                "focused_stream_id": "strm-1",
                "simulate_stream": {"action": "upsert", "id": "strm-1", "participant_identity": "bob", "source": "whip", "title": "Demo", "status": "live"},
            },
        )
        assert_true(not ls_up.get("isError") and ls_up["structuredContent"]["stream_count"] == 1, f"{label}: live stage upsert failed: {ls_up}")
        assert_true("stream_key" not in json.dumps(ls_up) and "ingest_url" not in json.dumps(ls_up), f"{label}: live stage leaked ingest secret")
        ls_bad = cli.call_tool("client_set_live_stage", {"layout_mode": "invalid_mode"})
        assert_true(ls_bad.get("isError") is True, f"{label}: expected invalid layout_mode error")

        # Additive v2 fields on client_get_state.
        st = cli.call_tool("client_get_state")
        assert_true(not st.get("isError"), f"{label}: client_get_state failed")
        st_sc = st["structuredContent"]
        for field in ["dm_count", "total_unread_count", "total_unread_mention_count", "loopback_mode", "stage_layout_mode", "voice_ai_tier"]:
            assert_true(field in st_sc, f"{label}: client_get_state missing v2 field {field}: {st_sc}")
        assert_true(st_sc["loopback_mode"] == "local" and st_sc["stage_layout_mode"] == "spotlight" and st_sc["voice_ai_tier"] == "enhanced", f"{label}: unexpected state v2 fields: {st_sc}")
        checks += 39

        for uri in sorted(expected_res):
            rr = cli.rpc("resources/read", {"uri": uri})
            extras = [minted_token]
            if uri == "mumbo-client://events":
                extras.extend([client_dm_sentinel, client_dm_edit_sentinel])
            check_no_secrets(f"{label}:resource:{uri}", json.dumps(rr), extras)
            if uri == "mumbo-client://live-stage":
                assert_true("stream_key" not in json.dumps(rr) and "ingest_url" not in json.dumps(rr), f"{label}: live-stage resource leaked ingest secret")
            checks += 1
        for pname in sorted(expected_prompts):
            pr = cli.rpc("prompts/get", {"name": pname})
            assert_true(len(pr.get("messages", [])) > 0, f"{label}: empty prompt {pname}")
            checks += 1

        ev = cli.call_tool("client_list_events", {"limit": 100})
        check_no_secrets(f"{label}:client_list_events", json.dumps(ev), [minted_token, client_dm_sentinel, client_dm_edit_sentinel])
        disc = cli.call_tool("client_disconnect")
        assert_true(disc["structuredContent"]["connection_state"]["status"] == "disconnected", f"{label}: disconnect failed")
        checks += 2

        return {
            "suite": label,
            "status": "pass",
            "checks": checks,
            "tools_count": len(actual_tools),
            "resources_count": len(actual_res),
        }
    finally:
        cli.close()


WEB_STDIO_RUNNER = r"""
import readline from "node:readline";
import { MumboWebClientMCPBridge } from "./clients/web/src/index.ts";
const bridge = new MumboWebClientMCPBridge({ platform: "web" });
const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
for await (const line of rl) {
  if (!line.trim()) continue;
  const reply = bridge.handleJson(line);
  if (reply !== null) process.stdout.write(reply + "\n");
}
"""


def main() -> int:
    parser = argparse.ArgumentParser(description="Run Mumbo AI-agent full-feature MCP E2E suite.")
    parser.add_argument("--skip-apple", action="store_true", help="Skip Apple MumboAppleMCP client suite.")
    parser.add_argument("--json-report", type=Path, default=None, help="Optional path to write JSON coverage report.")
    args = parser.parse_args()

    skip_apple = args.skip_apple or platform.system() != "Darwin"
    results: list[dict[str, Any]] = []
    contract = load_mcp_contract()

    with tempfile.TemporaryDirectory(prefix="mumbo-mcp-e2e-") as tmpdir:
        server_bin = Path(tmpdir) / "mumbo-server"
        print("[1/6] Building mumbo-server...")
        subprocess.run(
            ["go", "build", "-o", str(server_bin), "./cmd/mumbo-server"],
            cwd=str(REPO_ROOT / "server"),
            check=True,
        )

        print("[2/6] Running server HTTP /mcp fail-closed check (default MUMBO_MCP_ADMIN_TOOLS=false)...")
        fc_res = run_server_fail_closed_suite(contract, server_bin)
        results.append(fc_res)
        print(f"  PASS server_fail_closed ({fc_res['checks']} checks, {fc_res['tools_count']} tools, {fc_res['resources_count']} resources, {fc_res['prompts_count']} prompts)")

        print("[3/6] Running server HTTP /mcp full-feature E2E & contract parity...")
        http_res, channels, minted_token = run_server_http_suite(contract, server_bin)
        results.append(http_res)
        print(f"  PASS server_http ({http_res['checks']} checks, {http_res['tools_count']} tools, {http_res['resources_count']} resources, {http_res['prompts_count']} prompts)")

        print("[4/6] Running server --mcp-stdio purity & roundtrip...")
        stdio_res = run_server_stdio_suite(contract, server_bin)
        results.append(stdio_res)
        print(f"  PASS server_stdio ({stdio_res['checks']} checks)")

        print("[5/6] Running Rust desktop client MCP E2E...")
        rust_bin = REPO_ROOT / "core" / "target" / "debug" / "mumbo-client-mcp"
        subprocess.run(
            ["cargo", "build", "--quiet", "--manifest-path", str(REPO_ROOT / "core" / "Cargo.toml"), "--bin", "mumbo-client-mcp"],
            check=True,
        )
        rust_cli = StdioMcpClient([str(rust_bin), "--platform", "desktop", "--stdio"], cwd=REPO_ROOT)
        rust_res = run_client_battery("client_rust", rust_cli, contract, channels, minted_token)
        results.append(rust_res)
        print(f"  PASS client_rust ({rust_res['checks']} checks, {rust_res['tools_count']} tools, {rust_res['resources_count']} resources)")

        print("[6/6] Running Web TypeScript client MCP E2E" + (" (Apple skipped)" if skip_apple else " + Apple Swift client MCP E2E") + "...")
        web_cli = StdioMcpClient(["node", "--input-type=module", "-e", WEB_STDIO_RUNNER], cwd=REPO_ROOT)
        web_res = run_client_battery("client_web", web_cli, contract, channels, minted_token)
        results.append(web_res)
        print(f"  PASS client_web ({web_res['checks']} checks, {web_res['tools_count']} tools, {web_res['resources_count']} resources)")

        if skip_apple:
            results.append({"suite": "client_apple", "status": "skipped", "checks": 0})
            print("  SKIP client_apple")
        else:
            subprocess.run(
                ["swift", "build", "--package-path", str(REPO_ROOT / "clients" / "apple"), "--product", "MumboAppleMCP"],
                check=True,
                stdout=subprocess.DEVNULL,
            )
            apple_bin = subprocess.check_output(
                ["swift", "build", "--package-path", str(REPO_ROOT / "clients" / "apple"), "--show-bin-path"],
                text=True,
            ).strip()
            apple_cli = StdioMcpClient([str(Path(apple_bin) / "MumboAppleMCP"), "--platform", "apple", "--stdio"], cwd=REPO_ROOT)
            apple_res = run_client_battery("client_apple", apple_cli, contract, channels, minted_token)
            results.append(apple_res)
            print(f"  PASS client_apple ({apple_res['checks']} checks, {apple_res['tools_count']} tools, {apple_res['resources_count']} resources)")

    total_checks = sum(r.get("checks", 0) for r in results)
    summary = {"status": "pass", "total_checks": total_checks, "suites": results}
    if args.json_report:
        args.json_report.parent.mkdir(parents=True, exist_ok=True)
        args.json_report.write_text(json.dumps(summary, indent=2) + "\n", encoding="utf-8")

    print(f"\nALL MCP AGENT E2E SUITES PASSED ({total_checks} checks total).")
    return 0


if __name__ == "__main__":
    try:
        sys.exit(main())
    except E2EFailure as exc:
        print(f"\nMCP AGENT E2E FAILED: {exc}", file=sys.stderr)
        sys.exit(1)
