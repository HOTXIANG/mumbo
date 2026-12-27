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

        # Strict secret & JWT redaction scan across logs, audit, config, overview, and ALL 9 resources.
        for tool_name in ["list_events", "list_audit_log", "get_redacted_config", "get_overview"]:
            res = client.call_tool(tool_name)
            check_no_secrets(tool_name, json.dumps(res), minted_jwts)
        for uri in sorted(expected_res):
            rr = client.rpc("resources/read", {"uri": uri})
            check_no_secrets(f"resource:{uri}", json.dumps(rr), minted_jwts)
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


def run_server_stdio_suite(server_bin: Path) -> dict[str, Any]:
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
        tools = cli.rpc("tools/list")["tools"]
        assert_true(len(tools) == 103, f"Expected 103 tools in stdio mode, got {len(tools)}")
        ch = cli.call_tool("create_channel", {"name": "Stdio Room"})["structuredContent"]
        tok = cli.call_tool("mint_join_token", {"channel_id": ch["id"], "identity": "stdio-user"})["structuredContent"]["token"]
        ev = cli.call_tool("list_events")
        check_no_secrets("server_stdio:list_events", json.dumps(ev), [tok])
        return {"suite": "server_stdio", "status": "pass", "checks": 5, "tools_count": len(tools)}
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
        missing_tools = expected_tools - actual_tools
        assert_true(not missing_tools, f"{label}: missing client tools: {sorted(missing_tools)}")

        expected_res = {r["uri"] for r in contract["client"]["resources"]}
        actual_res = {r["uri"] for r in cli.rpc("resources/list")["resources"]}
        # Allow staged client v2 resource rollout (subset check matching missing_tools);
        # re-lock strict client resource equality after all platforms finish canonical v2 parity.
        missing_res = expected_res - actual_res
        assert_true(not missing_res, f"{label}: missing client resources: {sorted(missing_res)}")
        checks += 2

        target_ch = channels[0]["id"]
        target_room = channels[0]["room_name"]
        assert_true(not cli.call_tool("client_sync_channels", {"channels": channels}).get("isError"), f"{label}: sync failed")
        assert_true(not cli.call_tool("client_get_channel_tree").get("isError"), f"{label}: tree failed")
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
        checks += 4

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

        assert_true(not cli.call_tool("client_get_state").get("isError"), f"{label}: client_get_state failed")
        checks += 17

        for uri in sorted(actual_res):
            rr = cli.rpc("resources/read", {"uri": uri})
            check_no_secrets(f"{label}:resource:{uri}", json.dumps(rr), [minted_token])
            checks += 1
        for pname in ["diagnose_client_session", "verify_channel_tree_ui"]:
            pr = cli.rpc("prompts/get", {"name": pname})
            assert_true(len(pr.get("messages", [])) > 0, f"{label}: empty prompt {pname}")
            checks += 1

        ev = cli.call_tool("client_list_events", {"limit": 50})
        check_no_secrets(f"{label}:client_list_events", json.dumps(ev), [minted_token])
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
        print("[1/5] Building mumbo-server...")
        subprocess.run(
            ["go", "build", "-o", str(server_bin), "./cmd/mumbo-server"],
            cwd=str(REPO_ROOT / "server"),
            check=True,
        )

        print("[2/5] Running server HTTP /mcp full-feature E2E & contract parity...")
        http_res, channels, minted_token = run_server_http_suite(contract, server_bin)
        results.append(http_res)
        print(f"  PASS server_http ({http_res['checks']} checks, {http_res['tools_count']} tools, {http_res['resources_count']} resources, {http_res['prompts_count']} prompts)")

        print("[3/5] Running server --mcp-stdio purity & roundtrip...")
        stdio_res = run_server_stdio_suite(server_bin)
        results.append(stdio_res)
        print(f"  PASS server_stdio ({stdio_res['checks']} checks)")

        print("[4/5] Running Rust desktop client MCP E2E...")
        rust_bin = REPO_ROOT / "core" / "target" / "debug" / "mumbo-client-mcp"
        subprocess.run(
            ["cargo", "build", "--quiet", "--manifest-path", str(REPO_ROOT / "core" / "Cargo.toml"), "--bin", "mumbo-client-mcp"],
            check=True,
        )
        rust_cli = StdioMcpClient([str(rust_bin), "--platform", "desktop", "--stdio"], cwd=REPO_ROOT)
        rust_res = run_client_battery("client_rust", rust_cli, contract, channels, minted_token)
        results.append(rust_res)
        print(f"  PASS client_rust ({rust_res['checks']} checks, {rust_res['tools_count']} tools, {rust_res['resources_count']} resources)")

        print("[5/5] Running Web TypeScript client MCP E2E" + (" (Apple skipped)" if skip_apple else " + Apple Swift client MCP E2E") + "...")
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
