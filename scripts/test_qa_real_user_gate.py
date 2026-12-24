"""Offline unit tests for the 5-gate real-user release QA scripts."""

from __future__ import annotations

import base64
import hashlib
import hmac
import importlib.util
import json
import pathlib
import re
import subprocess
import sys
import unittest


REPO_ROOT = pathlib.Path(__file__).resolve().parent.parent
GATE_SCRIPT = REPO_ROOT / "scripts" / "qa_real_user_gate.py"
WIN_SCRIPT = REPO_ROOT / "scripts" / "qa_win_real_user.py"


def _load_module(name: str, path: pathlib.Path):
    spec = importlib.util.spec_from_file_location(name, str(path))
    assert spec is not None and spec.loader is not None
    mod = importlib.util.module_from_spec(spec)
    sys.modules[name] = mod
    spec.loader.exec_module(mod)
    return mod


gate = _load_module("qa_real_user_gate", GATE_SCRIPT)
win_gate = _load_module("qa_win_real_user", WIN_SCRIPT)


def _decode_b64url(segment: str) -> bytes:
    pad = "=" * ((4 - len(segment) % 4) % 4)
    return base64.urlsafe_b64decode(segment + pad)


class RealUserGateTests(unittest.TestCase):
    def test_mint_livekit_admin_jwt_hs256_claims_and_signature(self) -> None:
        token = gate.mint_livekit_admin_jwt("devkey", "secret", ttl_seconds=180)
        parts = token.split(".")
        self.assertEqual(len(parts), 3)
        header = json.loads(_decode_b64url(parts[0]))
        payload = json.loads(_decode_b64url(parts[1]))
        self.assertEqual(header, {"alg": "HS256", "typ": "JWT"})
        self.assertEqual(payload["iss"], "devkey")
        self.assertTrue(payload["video"]["roomAdmin"])
        self.assertTrue(payload["video"]["roomList"])
        self.assertEqual(payload["exp"] - payload["iat"], 180)

        expected_sig = hmac.new(
            b"secret", f"{parts[0]}.{parts[1]}".encode("ascii"), hashlib.sha256
        ).digest()
        self.assertEqual(_decode_b64url(parts[2]), expected_sig)

    def test_win_mint_livekit_admin_jwt_room_scope(self) -> None:
        token = win_gate.mint_livekit_admin_jwt("devkey", "secret", room="mumbo-root")
        payload = json.loads(_decode_b64url(token.split(".")[1]))
        self.assertEqual(payload["video"]["room"], "mumbo-root")
        self.assertTrue(payload["video"]["roomAdmin"])

    def test_normalize_http_url(self) -> None:
        for mod in (gate, win_gate):
            self.assertEqual(mod.normalize_http_url("ws://127.0.0.1:7880/"), "http://127.0.0.1:7880")
            self.assertEqual(mod.normalize_http_url("wss://sfu.example:443///"), "https://sfu.example:443")
            self.assertEqual(mod.normalize_http_url("http://127.0.0.1:7880"), "http://127.0.0.1:7880")

    def test_tier_a_vs_tier_b_verdict(self) -> None:
        tier_b_fail_only = [
            gate.GateResult("Launch (macOS)", "Tier A", "PASS", "ok"),
            gate.GateResult("Linux Runtime Compat", "Tier B", "FAIL", "glibc too new"),
        ]
        ok, verdict = gate.compute_verdict(tier_b_fail_only)
        self.assertTrue(ok)
        self.assertIn("PASS", verdict)

        tier_a_fail = [
            gate.GateResult("Real-Time Channel Sync", "Tier A", "FAIL", "404"),
            gate.GateResult("Linux Runtime Compat", "Tier B", "SKIP", "skipped"),
        ]
        ok2, verdict2 = gate.compute_verdict(tier_a_fail)
        self.assertFalse(ok2)
        self.assertIn("BLOCKED", verdict2)

    def test_livekit_adapter_audit_passes_on_repo_source(self) -> None:
        adapter_path = REPO_ROOT / "core" / "crates" / "mumbo-voice" / "src" / "livekit_adapter.rs"
        ok, findings = gate.audit_livekit_adapter_source(adapter_path.read_text(encoding="utf-8"))
        self.assertTrue(ok, f"Expected livekit_adapter.rs audit to pass, got: {findings}")

    def test_livekit_adapter_audit_fails_on_stubs_and_ignores_comments(self) -> None:
        stub_missing_subscribed = """
        // RoomEvent::TrackSubscribed NativeAudioStream
        /* RoomEvent::TrackUnsubscribed */
        fn run() { let _ = PlatformAudio::new(); }
        """
        ok, findings = gate.audit_livekit_adapter_source(stub_missing_subscribed)
        self.assertFalse(ok)
        self.assertTrue(any("TrackSubscribed" in f for f in findings))
        self.assertTrue(any("TrackUnsubscribed" in f for f in findings))
        self.assertTrue(any("playback sink" in f for f in findings))

        stub_missing_sink = """
        match event {
            RoomEvent::TrackSubscribed { .. } => {}
            RoomEvent::TrackUnsubscribed { .. } => {}
            _ => {}
        }
        """
        ok2, findings2 = gate.audit_livekit_adapter_source(stub_missing_sink)
        self.assertFalse(ok2)
        self.assertTrue(any("playback sink" in f for f in findings2))

    def test_glibc_version_threshold_logic(self) -> None:
        self.assertEqual(gate.evaluate_glibc_version("GLIBC_2.43", "libmumbo_voice.so").status, "FAIL")
        self.assertEqual(gate.evaluate_glibc_version("GLIBC_2.39", "libmumbo_voice.so").status, "FAIL")
        self.assertEqual(gate.evaluate_glibc_version("GLIBC_2.35", "libmumbo_voice.so").status, "PASS")
        self.assertEqual(gate.evaluate_glibc_version("GLIBC_2.31", "libmumbo_core.so").status, "PASS")
        self.assertEqual(gate.evaluate_glibc_version(None, None).status, "SKIP")

    def test_parse_sse_block_extracts_event_and_json_type(self) -> None:
        ev_type, data_text = gate._parse_sse_block(
            'id: 7\nevent: channel_created\ndata: {"id":7,"type":"channel_created","channel_id":"c1"}'
        )
        self.assertEqual(ev_type, "channel_created")
        self.assertIn('"channel_id":"c1"', data_text)

        ev_type2, _ = gate._parse_sse_block('data: {"id":8,"type":"channel_deleted","channel_id":"c1"}')
        self.assertEqual(ev_type2, "channel_deleted")

    def test_cli_help_succeeds(self) -> None:
        for script in (GATE_SCRIPT, WIN_SCRIPT):
            res = subprocess.run(
                [sys.executable, "-B", str(script), "--help"],
                capture_output=True,
                text=True,
                timeout=10,
                check=False,
            )
            self.assertEqual(res.returncode, 0, f"{script.name} --help failed: {res.stderr}")
            self.assertIn("--server-url", res.stdout)

    def test_no_hardcoded_private_lan_strings(self) -> None:
        # Match RFC1918 private addresses, mDNS hostnames, or ephemeral bearer tokens.
        oct_a = "192"
        oct_b = "168"
        forbidden = re.compile(rf"{oct_a}\.{oct_b}\.|10\.\d+\.\d+\.\d+|\.local\b|mumbo-(?:live|qa)-[0-9a-f]{{8,}}")
        for path in (GATE_SCRIPT, WIN_SCRIPT, REPO_ROOT / "docs" / "REAL_USER_QA_TESTING.md"):
            content = path.read_text(encoding="utf-8")
            self.assertIsNone(
                forbidden.search(content),
                f"Found potential private LAN literal in {path.name}",
            )


if __name__ == "__main__":
    unittest.main()
