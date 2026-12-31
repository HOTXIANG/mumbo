"""Offline unit tests for the 7-gate real-user release QA scripts."""

from __future__ import annotations

import base64
import hashlib
import hmac
import http.server
import importlib.util
import io
import json
import pathlib
import re
import socket
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import unittest
import urllib.parse
import urllib.request
from datetime import datetime, timezone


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


def _build_synthetic_elf64(
    versions: list[tuple[int, str, int]],
    symbols: list[tuple[str, int, int, int]],
) -> bytes:
    """Build a minimal ELF64 LE object with .dynstr, .dynsym, .gnu.version, .gnu.version_r."""
    shstrtab = bytearray(b"\x00")
    def add_shstr(name: str) -> int:
        off = len(shstrtab)
        shstrtab.extend(name.encode("ascii") + b"\x00")
        return off

    dynstr = bytearray(b"\x00")
    def add_dynstr(name: str) -> int:
        off = len(dynstr)
        dynstr.extend(name.encode("ascii") + b"\x00")
        return off

    libc_off = add_dynstr("libc.so.6")
    # Build .gnu.version_r (single Verneed with len(versions) Vernaux entries)
    verneed = bytearray(struct.pack("<HHIII", 1, len(versions), libc_off, 16, 0))
    for i, (vidx, vname, vflags) in enumerate(versions):
        vnext = 16 if i + 1 < len(versions) else 0
        verneed.extend(struct.pack("<IHHII", 0, vflags, vidx, add_dynstr(vname), vnext))

    # Build .dynsym and .gnu.version (index 0 is NULL symbol)
    dynsym = bytearray(24)
    gnu_ver = bytearray(struct.pack("<H", 0))
    for sname, st_bind, st_shndx, vidx in symbols:
        st_info = (st_bind << 4) | 2  # STT_FUNC
        dynsym.extend(struct.pack("<IBBHQQ", add_dynstr(sname), st_info, 0, st_shndx, 0, 0))
        gnu_ver.extend(struct.pack("<H", vidx))

    names = [".shstrtab", ".dynstr", ".dynsym", ".gnu.version", ".gnu.version_r"]
    name_offs = {n: add_shstr(n) for n in names}

    sections_raw: list[tuple[str, int, bytes, int, int]] = [
        (".shstrtab", 3, bytes(shstrtab), 0, 0),
        (".dynstr", 3, bytes(dynstr), 0, 0),
        (".dynsym", 11, bytes(dynsym), 0, 24),
        (".gnu.version", 0x6FFFFFFF, bytes(gnu_ver), 0, 2),
        (".gnu.version_r", 0x6FFFFFFE, bytes(verneed), 1, 0),
    ]
    header_size = 64
    body = bytearray()
    shdrs = bytearray(64)  # SHT_NULL
    cur = header_size
    for name, sh_type, content, sh_info, sh_entsize in sections_raw:
        name_off = name_offs[name]
        body.extend(content)
        shdrs.extend(struct.pack("<IIQQQQIIQQ", name_off, sh_type, 0, 0, cur, len(content), 0, sh_info, 1, sh_entsize))
        cur += len(content)

    shoff = header_size + len(body)
    ehdr = bytearray(64)
    ehdr[0:7] = b"\x7fELF\x02\x01\x01"
    struct.pack_into("<Q", ehdr, 40, shoff)
    struct.pack_into("<HHH", ehdr, 58, 64, 1 + len(sections_raw), 1)
    return bytes(ehdr) + bytes(body) + bytes(shdrs)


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
        res = gate.evaluate_glibc_version(
            "GLIBC_2.34",
            "mumbo-linux",
            weak_max_ver="GLIBC_2.39",
            weak_max_file="mumbo-linux",
        )
        self.assertEqual(res.status, "PASS")
        self.assertIn("weak optional ref GLIBC_2.39", res.detail)
        self.assertEqual(
            gate.evaluate_glibc_version(
                "GLIBC_2.34",
                "mumbo-linux",
                weak_max_ver="GLIBC_2.43",
                weak_max_file="mumbo-linux",
            ).status,
            "FAIL",
        )
        self.assertEqual(
            gate.evaluate_glibc_version(
                "GLIBC_2.34",
                "libmumbo_voice.so",
                weak_max_ver="GLIBC_2.39",
                weak_max_file="libmumbo_voice.so",
                max_weak_allowed=(2, 35),
            ).status,
            "FAIL",
        )

    def test_parse_objdump_and_readelf_split_weak_versions(self) -> None:
        objdump_out = "\n".join([
            "0000000000000000      DF *UND*\t0000000000000000 (GLIBC_2.34) __libc_start_main",
            "0000000000000000  w   DF *UND*\t0000000000000000 (GLIBC_2.39) pidfd_spawnp",
            "0000000000000000  w   DF *UND*\t0000000000000000 (GLIBC_2.39) pidfd_getpid",
        ])
        self.assertEqual(gate.parse_objdump_glibc_versions(objdump_out), (["GLIBC_2.34"], ["GLIBC_2.39"]))

        objdump_mixed = "\n".join([
            "0000000000000000  w   DF *UND*\t0000000000000000 (GLIBC_2.39) pidfd_spawnp",
            "0000000000000000      DF *UND*\t0000000000000000 (GLIBC_2.39) strong_sym",
        ])
        self.assertEqual(gate.parse_objdump_glibc_versions(objdump_mixed), (["GLIBC_2.39"], []))

        readelf_out = "\n".join([
            "  0x0170:   Name: GLIBC_2.34  Flags: none  Version: 2",
            "  0x0180:   Name: GLIBC_2.39  Flags: WEAK  Version: 11",
        ])
        self.assertEqual(gate.parse_readelf_glibc_versions(readelf_out), (["GLIBC_2.34"], ["GLIBC_2.39"]))

    def test_elf_parser_and_tarball_gate_distinguish_weak_refs(self) -> None:
        core_elf = _build_synthetic_elf64([(2, "GLIBC_2.34", 0)], [("pthread_create", 1, 0, 2)])
        voice_elf = _build_synthetic_elf64([(2, "GLIBC_2.35", 0)], [("hypot", 1, 0, 2)])
        gui_weak_239 = _build_synthetic_elf64(
            [(2, "GLIBC_2.34", 0), (3, "GLIBC_2.39", 0x2)],
            [("pthread_create", 1, 0, 2), ("pidfd_spawnp", 2, 0, 3)],
        )
        gui_strong_239 = _build_synthetic_elf64(
            [(2, "GLIBC_2.34", 0), (3, "GLIBC_2.39", 0x2)],
            [("pthread_create", 1, 0, 2), ("strong_239", 1, 0, 3)],
        )
        voice_weak_239 = _build_synthetic_elf64(
            [(2, "GLIBC_2.35", 0), (3, "GLIBC_2.39", 0x2)],
            [("hypot", 1, 0, 2), ("pidfd_spawnp", 2, 0, 3)],
        )
        self.assertEqual(
            gate.extract_glibc_symbol_versions_from_elf_bytes(gui_weak_239),
            (["GLIBC_2.34"], ["GLIBC_2.39"]),
        )
        self.assertEqual(
            gate.extract_glibc_symbol_versions_from_elf_bytes(gui_strong_239),
            (["GLIBC_2.34", "GLIBC_2.39"], []),
        )

        def write_tar(path: pathlib.Path, files: dict[str, bytes]) -> None:
            with tarfile.open(path, "w:gz") as tf:
                for name, blob in files.items():
                    info = tarfile.TarInfo(f"mumbo-linux-x64/{name}")
                    info.size = len(blob)
                    tf.addfile(info, io.BytesIO(blob))

        with tempfile.TemporaryDirectory() as tmp:
            ok_tar = pathlib.Path(tmp) / "ok.tar.gz"
            write_tar(ok_tar, {"libmumbo_core.so": core_elf, "libmumbo_voice.so": voice_elf, "mumbo-linux": gui_weak_239})
            ok_res = gate.gate_linux_runtime_compat(str(ok_tar), False)
            self.assertEqual(ok_res.status, "PASS", ok_res.detail)
            self.assertIn("weak optional ref GLIBC_2.39", ok_res.detail)

            bad_gui_tar = pathlib.Path(tmp) / "bad-gui.tar.gz"
            write_tar(bad_gui_tar, {"libmumbo_core.so": core_elf, "libmumbo_voice.so": voice_elf, "mumbo-linux": gui_strong_239})
            self.assertEqual(gate.gate_linux_runtime_compat(str(bad_gui_tar), False).status, "FAIL")

            bad_voice_tar = pathlib.Path(tmp) / "bad-voice.tar.gz"
            write_tar(bad_voice_tar, {"libmumbo_core.so": core_elf, "libmumbo_voice.so": voice_weak_239, "mumbo-linux": gui_weak_239})
            self.assertEqual(gate.gate_linux_runtime_compat(str(bad_voice_tar), False).status, "FAIL")

            # STB_WEAK symbol whose Vernaux lacks VER_FLG_WEAK must stay required and FAIL.
            gui_weak_sym_strong_ver = _build_synthetic_elf64(
                [(2, "GLIBC_2.34", 0), (3, "GLIBC_2.39", 0)],
                [("pthread_create", 1, 0, 2), ("pidfd_spawnp", 2, 0, 3)],
            )
            self.assertEqual(
                gate.extract_glibc_symbol_versions_from_elf_bytes(gui_weak_sym_strong_ver),
                (["GLIBC_2.34", "GLIBC_2.39"], []),
            )
            bad_strong_ver_tar = pathlib.Path(tmp) / "bad-strong-ver.tar.gz"
            write_tar(bad_strong_ver_tar, {"libmumbo_core.so": core_elf, "libmumbo_voice.so": voice_elf, "mumbo-linux": gui_weak_sym_strong_ver})
            self.assertEqual(gate.gate_linux_runtime_compat(str(bad_strong_ver_tar), False).status, "FAIL")

    def test_elf_parser_edge_cases_and_fail_closed_fallbacks(self) -> None:
        # Multi-Vernaux with same version name (one weak, one strong) -> required.
        dup_ver = _build_synthetic_elf64(
            [(2, "GLIBC_2.34", 0), (3, "GLIBC_2.39", 0x2), (4, "GLIBC_2.39", 0)],
            [("pthread_create", 1, 0, 2), ("pidfd_spawnp", 2, 0, 3)],
        )
        self.assertEqual(
            gate.extract_glibc_symbol_versions_from_elf_bytes(dup_ver),
            (["GLIBC_2.34", "GLIBC_2.39"], []),
        )

        # GLIBC_PRIVATE must be ignored cleanly without ValueError.
        with_private = _build_synthetic_elf64(
            [(2, "GLIBC_2.34", 0), (3, "GLIBC_PRIVATE", 0), (4, "GLIBC_2.39", 0x2)],
            [("pthread_create", 1, 0, 2), ("_dl_sym", 1, 0, 3), ("pidfd_spawnp", 2, 0, 4)],
        )
        self.assertEqual(
            gate.extract_glibc_symbol_versions_from_elf_bytes(with_private),
            (["GLIBC_2.34"], ["GLIBC_2.39"]),
        )

        # Truncated ELF header / payload -> None.
        self.assertIsNone(gate.extract_glibc_symbol_versions_from_elf_bytes(b"\x7fELF\x02\x01\x01" + b"\x00" * 10))
        valid = _build_synthetic_elf64(
            [(2, "GLIBC_2.34", 0), (3, "GLIBC_2.39", 0x2)],
            [("pthread_create", 1, 0, 2), ("pidfd_spawnp", 2, 0, 3)],
        )
        self.assertIsNone(gate.extract_glibc_symbol_versions_from_elf_bytes(valid[:-16]))

        # Missing .dynsym or .gnu.version -> None.
        def patch_section_name(blob: bytes, old_name: bytes, new_name: bytes) -> bytes:
            assert len(old_name) == len(new_name)
            idx = blob.index(old_name + b"\x00")
            return blob[:idx] + new_name + blob[idx + len(old_name):]

        self.assertIsNone(gate.extract_glibc_symbol_versions_from_elf_bytes(patch_section_name(valid, b".dynsym", b".notdyn")))
        self.assertIsNone(gate.extract_glibc_symbol_versions_from_elf_bytes(patch_section_name(valid, b".gnu.version", b".gnu.versioX")))

        # Invalid entsize (< 24, including 0) on .dynsym -> None.
        shoff = struct.unpack_from("<Q", valid, 40)[0]
        # .dynsym is section index 3 (0=NULL, 1=.shstrtab, 2=.dynstr, 3=.dynsym, 4=.gnu.version)
        for bad_entsize in (0, 16):
            mut = bytearray(valid)
            struct.pack_into("<Q", mut, shoff + 3 * 64 + 56, bad_entsize)
            self.assertIsNone(gate.extract_glibc_symbol_versions_from_elf_bytes(bytes(mut)))

        # Length mismatch (.gnu.version shorter than .dynsym) -> None.
        mut_short_ver = bytearray(valid)
        cur_ver_size = struct.unpack_from("<Q", mut_short_ver, shoff + 4 * 64 + 32)[0]
        struct.pack_into("<Q", mut_short_ver, shoff + 4 * 64 + 32, cur_ver_size - 2)
        self.assertIsNone(gate.extract_glibc_symbol_versions_from_elf_bytes(bytes(mut_short_ver)))

        # Out-of-bounds section offset/size -> None.
        mut_oob = bytearray(valid)
        struct.pack_into("<Q", mut_oob, shoff + 2 * 64 + 32, len(valid) + 100)
        self.assertIsNone(gate.extract_glibc_symbol_versions_from_elf_bytes(bytes(mut_oob)))

        # Unterminated string in .dynstr -> None.
        mut_cstr = bytearray(valid)
        dynstr_off = struct.unpack_from("<Q", mut_cstr, shoff + 2 * 64 + 24)[0]
        dynstr_size = struct.unpack_from("<Q", mut_cstr, shoff + 2 * 64 + 32)[0]
        for i in range(dynstr_off + 1, dynstr_off + dynstr_size):
            if mut_cstr[i] == 0:
                mut_cstr[i] = ord("X")
        self.assertIsNone(gate.extract_glibc_symbol_versions_from_elf_bytes(bytes(mut_cstr)))

        # Fallback path must fail closed (treat weak-looking tool output as required).
        self.assertIsNone(gate._cstr(b"abc", 0))
        self.assertIsNone(gate._cstr(b"abc\x00", 10))
        with tempfile.TemporaryDirectory() as tmp:
            fake_elf = pathlib.Path(tmp) / "fake"
            fake_elf.write_bytes(b"\x7fELF\x01\x01\x01" + b"\x00" * 57)  # ELF32 -> primary returns None
            orig_run = gate.subprocess.run
            try:
                def fake_run(cmd, **_kwargs):
                    out = (
                        "  0x0170:   Name: GLIBC_2.34  Flags: none  Version: 2\n"
                        "  0x0180:   Name: GLIBC_2.39  Flags: WEAK  Version: 11\n"
                        if cmd[0] == "readelf"
                        else "0000000000000000  w   DF *UND*\t0000000000000000 (GLIBC_2.39) pidfd_spawnp\n"
                    )
                    return subprocess.CompletedProcess(cmd, 0, stdout=out, stderr="")
                gate.subprocess.run = fake_run
                self.assertEqual(gate.extract_glibc_symbol_versions(fake_elf), (["GLIBC_2.34", "GLIBC_2.39"], []))
                self.assertEqual(gate.extract_glibc_versions_with_tools(fake_elf), ["GLIBC_2.34", "GLIBC_2.39"])
            finally:
                gate.subprocess.run = orig_run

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

    def test_win_event_log_ps_scopes_path_and_time_cutoff(self) -> None:
        ps = win_gate.build_event_log_check_ps(
            r"C:/QA Builds/mumbo (preview)+v1.0/O'Brien/",
            crash_lookback_hours=12.5,
        )
        # Single quote in directory is PowerShell-escaped by doubling.
        self.assertIn("$d = 'C:/QA Builds/mumbo (preview)+v1.0/O''Brien/'", ps)
        # Path normalization + regex escape + exact binary alternation + boundaries.
        self.assertIn(".Replace('/', '\\').TrimEnd('\\')", ps)
        self.assertIn("[regex]::Escape($normDir)", ps)
        self.assertIn(r"Mumbo\.Windows\.exe|mumbo_core\.dll|mumbo_voice\.dll", ps)
        self.assertIn("(?![A-Za-z0-9_.-])", ps)
        self.assertIn("(?<![A-Za-z0-9_\\\\/.-])", ps)
        # Both exe LastWriteTimeUtc and configurable lookback cutoff in UTC.
        self.assertIn("LastWriteTimeUtc", ps)
        self.assertIn(".ToUniversalTime().AddHours(-12.5)", ps)
        self.assertIn("evTimeUtc -lt $cutoff", ps)
        self.assertIn("if ($null -eq $ev) { continue }", ps)
        self.assertIn("STALE_CRASHES=$stale;OTHER_DIR_CRASHES=$otherDir", ps)

        # Lookback 0 disables time-window cutoff and uses only exe timestamp.
        ps_zero = win_gate.build_event_log_check_ps(r"C:\qa\mumbo", crash_lookback_hours=0)
        self.assertIn("$lookbackCutoff = $null;", ps_zero)

        # Negative or non-finite lookback rejected.
        for bad in (-1.0, float("nan"), float("inf")):
            with self.assertRaises(ValueError):
                win_gate.build_event_log_check_ps(r"C:\qa\mumbo", crash_lookback_hours=bad)

        # Verify regex semantics faithfully against normalized messages.
        def compile_target_regex(win_dir: str) -> re.Pattern[str]:
            norm = win_dir.strip().replace("/", "\\").rstrip("\\")
            if re.match(r"^[A-Za-z]:$", norm):
                norm += "\\"
            sep = "" if norm.endswith("\\") else r"\\"
            return re.compile(
                r"(?i)(?<![A-Za-z0-9_\\/.-])"
                + re.escape(norm)
                + sep
                + r"(?:Mumbo\.Windows\.exe|mumbo_core\.dll|mumbo_voice\.dll)(?![A-Za-z0-9_.-])"
            )

        pat = compile_target_regex(r"C:/qa/mumbo (v1.0)+/")
        for should_match in (
            r"Faulting application path: C:\qa\mumbo (v1.0)+\Mumbo.Windows.exe",
            r"Faulting module path: c:\QA\MUMBO (V1.0)+\mumbo_core.dll",
            r"Faulting module path: C:/qa/mumbo (v1.0)+/mumbo_voice.dll".replace("/", "\\"),
        ):
            self.assertIsNotNone(pat.search(should_match), f"Expected match: {should_match}")

        for should_not_match in (
            r"Faulting application path: C:\qa\mumbo (v1.0)+old\Mumbo.Windows.exe",
            r"Faulting application path: C:\qa\mumbo (v1.0)+\sub\Mumbo.Windows.exe",
            r"Faulting application path: C:\other\Mumbo.Windows.exe",
            r"Faulting application path: C:\qa\mumbo (v1.0)+\Mumbo.Windows.exe.bak",
            r"Faulting application path: C:\qa\mumboX(v1.0)+\Mumbo.Windows.exe",
        ):
            self.assertIsNone(pat.search(should_not_match), f"Unexpected match: {should_not_match}")

        root_pat = compile_target_regex("C:\\")
        self.assertIsNotNone(root_pat.search(r"Faulting path: C:\Mumbo.Windows.exe"))
        self.assertIsNone(root_pat.search(r"Faulting path: C:\old\Mumbo.Windows.exe"))

    def test_win_event_log_output_parsing_and_ssh_encoding(self) -> None:
        ok, detail = win_gate.parse_event_log_check_output(
            "FILES=True,True,True;CRASHES=0;STALE_CRASHES=4;OTHER_DIR_CRASHES=2\n",
            0,
        )
        self.assertTrue(ok)
        self.assertIn("files_present=True", detail)
        self.assertIn("recent_app_eventlog_crashes=0", detail)
        self.assertIn("filtered_stale_crashes=4", detail)
        self.assertIn("filtered_out_of_scope_crashes=2", detail)

        # Target-directory crash MUST still fail W-U0.
        ok_crash, detail_crash = win_gate.parse_event_log_check_output(
            "FILES=True,True,True;CRASHES=1;STALE_CRASHES=3;OTHER_DIR_CRASHES=5\n",
            0,
        )
        self.assertFalse(ok_crash)
        self.assertIn("recent_app_eventlog_crashes=1", detail_crash)
        self.assertIn("filtered_stale_crashes=3", detail_crash)
        self.assertIn("filtered_out_of_scope_crashes=5", detail_crash)

        # Missing binary fails W-U0.
        ok_missing, _ = win_gate.parse_event_log_check_output(
            "FILES=True,False,True;CRASHES=0;STALE_CRASHES=0;OTHER_DIR_CRASHES=0\n",
            0,
        )
        self.assertFalse(ok_missing)

        # Legacy format without filtered fields still parses cleanly.
        ok_legacy, detail_legacy = win_gate.parse_event_log_check_output("FILES=True,True,True;CRASHES=0\n", 0)
        self.assertTrue(ok_legacy)
        self.assertIn("filtered_stale_crashes=0", detail_legacy)
        self.assertIn("filtered_out_of_scope_crashes=0", detail_legacy)

        # Missing FILES= marker fails.
        ok_bad, _ = win_gate.parse_event_log_check_output("no output", 1)
        self.assertFalse(ok_bad)

        # Verify check_event_log_and_exe encodes the scoped PS script in UTF-16LE.
        captured_cmds: list[str] = []
        orig_run_ssh = win_gate.run_ssh
        try:
            def fake_run_ssh(_host: str, cmd: str, timeout: int = 120):
                captured_cmds.append(cmd)
                return subprocess.CompletedProcess(
                    ["ssh"],
                    0,
                    stdout="FILES=True,True,True;CRASHES=0;STALE_CRASHES=2;OTHER_DIR_CRASHES=1\n",
                    stderr="",
                )

            win_gate.run_ssh = fake_run_ssh
            ok_ssh, detail_ssh = win_gate.check_event_log_and_exe(
                "win-host", r"C:\qa\target", crash_lookback_hours=6
            )
            self.assertTrue(ok_ssh)
            self.assertIn("filtered_stale_crashes=2", detail_ssh)
            self.assertIn("filtered_out_of_scope_crashes=1", detail_ssh)
            self.assertEqual(len(captured_cmds), 1)
            self.assertIn("-EncodedCommand ", captured_cmds[0])
            b64_part = captured_cmds[0].split("-EncodedCommand ", 1)[1].strip()
            decoded_ps = base64.b64decode(b64_part).decode("utf-16le")
            self.assertIn(r"$d = 'C:\qa\target'", decoded_ps)
            self.assertIn("AddHours(-6)", decoded_ps)
        finally:
            win_gate.run_ssh = orig_run_ssh

    def test_win_wu1_admin_probe_orchestration_and_zero_token_leakage(self) -> None:
        secret_token = "super-secret-admin-tok-851"
        admin_url = "http://admin.internal:8090"
        server_url = "http://mumbo.internal:8080"

        self.assertTrue(win_gate.should_use_admin_channel_probe(admin_url, secret_token))
        self.assertFalse(win_gate.should_use_admin_channel_probe(admin_url, None))
        self.assertFalse(win_gate.should_use_admin_channel_probe(admin_url, "   "))
        self.assertFalse(win_gate.should_use_admin_channel_probe("", secret_token))

        # Remote command switches mode without ever containing the admin token.
        cmd_admin = win_gate.build_remote_probe_command(r"C:\Temp\probe", server_url, "abc123", True)
        self.assertTrue(cmd_admin.endswith(" external-channel-sync"))
        self.assertNotIn(secret_token, cmd_admin)
        self.assertNotIn(admin_url, cmd_admin)

        cmd_fallback = win_gate.build_remote_probe_command(r"C:\Temp\probe", server_url, "abc123", False)
        self.assertTrue(cmd_fallback.endswith(" client-channel-sync"))
        self.assertNotIn(secret_token, cmd_fallback)

        # Embedded C# keeps SSE auto-sync check (no RefreshChannelsAsync) and fallback path.
        self.assertIn("READY_FOR_CHANNEL_SYNC:", win_gate.CSHARP_PROGRAM)
        self.assertIn("CHANNEL_CREATED:", win_gate.CSHARP_PROGRAM)
        self.assertIn("CHANNEL_SYNC_DONE", win_gate.CSHARP_PROGRAM)
        self.assertIn("external-channel-sync", win_gate.CSHARP_PROGRAM)
        self.assertIn("sessionA.CreateChannelAsync", win_gate.CSHARP_PROGRAM)
        self.assertNotIn("RefreshChannelsAsync(", win_gate.CSHARP_PROGRAM)
        self.assertNotIn("admin_token", win_gate.CSHARP_PROGRAM.lower())
        self.assertNotIn("authorization", win_gate.CSHARP_PROGRAM.lower())
        # .csproj also never embeds credentials.
        csproj = win_gate.render_csproj(r"C:\qa\win")
        self.assertNotIn(secret_token, csproj)

        # End-to-end drive_probe_io handshake: create -> observe -> CHANNEL_SYNC_DONE -> delete.
        calls: list[tuple[str, str, dict | None, str | None]] = []
        orig_rest_json = win_gate.rest_json
        try:
            def fake_rest_json(method, url, body=None, timeout=10.0, bearer_token=None):
                calls.append((method, url, body, bearer_token))
                if method == "POST":
                    return 201, {"id": "ch-probe-42", "name": body["name"]}
                if method == "DELETE":
                    return 204, None
                raise AssertionError(f"Unexpected call: {method} {url}")

            win_gate.rest_json = fake_rest_json
            fake_stdout = io.StringIO(
                "\n".join(
                    [
                        'READY_FOR_CHANNEL_SYNC:{"root_id":"root","channel_name":"qa-sync-abc123"}',
                        "CHANNEL_SYNC_DONE",
                        'READY_FOR_SFU:{"room":"mumbo-v","client_a":"qa-win-a-abc123"}',
                        'RESULT_JSON:{"W-U1":{"passed":true,"detail":"Client B auto-synced channel ch-probe-42 within 3s"}}',
                    ]
                )
                + "\n"
            )
            fake_stdin = io.StringIO()
            results, sfu_check, stdout_lines, pending_id = win_gate.drive_probe_io(
                stdout_stream=fake_stdout,
                stdin_stream=fake_stdin,
                timeout=30,
                admin_url=admin_url,
                admin_token=secret_token,
                on_ready_for_sfu=lambda info: win_gate.CheckResult("W-M1", "Mic", True, f"room={info['room']}"),
            )

            self.assertEqual(pending_id, None)
            self.assertIsNotNone(results)
            self.assertTrue(results["W-U1"]["passed"])
            self.assertTrue(sfu_check is not None and sfu_check.passed)

            # Verify exact admin API calls with bearer token kept strictly in Python.
            self.assertEqual(len(calls), 2)
            self.assertEqual(calls[0][0], "POST")
            self.assertEqual(calls[0][1], f"{admin_url}/api/v1/admin/channels")
            self.assertEqual(calls[0][2]["parent_id"], "root")
            self.assertEqual(calls[0][2]["name"], "qa-sync-abc123")
            self.assertEqual(calls[0][3], secret_token)
            self.assertEqual(calls[1][0], "DELETE")
            self.assertEqual(calls[1][1], f"{admin_url}/api/v1/admin/channels/ch-probe-42")
            self.assertEqual(calls[1][3], secret_token)

            # Verify zero token leakage to remote stdin or captured stdout logs.
            stdin_sent = fake_stdin.getvalue()
            self.assertEqual(stdin_sent, "CHANNEL_CREATED:ch-probe-42\nCONTINUE\n")
            self.assertNotIn(secret_token, stdin_sent)
            self.assertNotIn(secret_token, "\n".join(stdout_lines))
        finally:
            win_gate.rest_json = orig_rest_json

    def test_win_wu1_admin_probe_error_redacts_token_and_cleans_pending_channel(self) -> None:
        secret_token = "leak-check-token-xyz"
        admin_url = "http://admin.internal:8090"
        orig_rest_json = win_gate.rest_json
        try:
            # Case 1: admin create fails with an exception echoing the token -> redacted before stdin.
            def failing_rest_json(method, url, body=None, timeout=10.0, bearer_token=None):
                raise RuntimeError(f"boom bearer {secret_token}")

            win_gate.rest_json = failing_rest_json
            fake_stdin = io.StringIO()
            fake_stdout = io.StringIO(
                'READY_FOR_CHANNEL_SYNC:{"root_id":"root","channel_name":"qa-sync-err"}\n'
                "CHANNEL_SYNC_DONE\n"
                'RESULT_JSON:{"W-U1":{"passed":false,"detail":"failed"}}\n'
            )
            _res, _sfu, _lines, pending_id = win_gate.drive_probe_io(
                stdout_stream=fake_stdout,
                stdin_stream=fake_stdin,
                timeout=30,
                admin_url=admin_url,
                admin_token=secret_token,
                on_ready_for_sfu=lambda _info: win_gate.CheckResult("W-M1", "Mic", False, "n/a"),
            )
            self.assertIsNone(pending_id)
            sent = fake_stdin.getvalue()
            self.assertTrue(sent.startswith("CHANNEL_CREATE_FAILED:"))
            self.assertNotIn(secret_token, sent)
            self.assertIn("[REDACTED]", sent)

            # Case 2: probe crashes before CHANNEL_SYNC_DONE -> pending channel id returned for finally cleanup.
            def ok_create(method, url, body=None, timeout=10.0, bearer_token=None):
                return 201, {"id": "ch-orphan/id"}

            win_gate.rest_json = ok_create
            fake_stdin2 = io.StringIO()
            fake_stdout2 = io.StringIO(
                'READY_FOR_CHANNEL_SYNC:{"root_id":"root","channel_name":"qa-sync-orphan"}\n'
            )
            _res2, _sfu2, _lines2, pending_id2 = win_gate.drive_probe_io(
                stdout_stream=fake_stdout2,
                stdin_stream=fake_stdin2,
                timeout=30,
                admin_url=admin_url,
                admin_token=secret_token,
                on_ready_for_sfu=lambda _info: win_gate.CheckResult("W-M1", "Mic", False, "n/a"),
            )
            self.assertEqual(pending_id2, "ch-orphan/id")

            # Verify DELETE URL-encodes channel ids containing slashes.
            deleted_urls: list[str] = []

            def capture_delete(method, url, body=None, timeout=10.0, bearer_token=None):
                deleted_urls.append(url)
                return 204, None

            win_gate.rest_json = capture_delete
            ok_del, err_del = win_gate.delete_admin_probe_channel(admin_url, secret_token, "ch-orphan/id")
            self.assertTrue(ok_del, err_del)
            self.assertEqual(deleted_urls, [f"{admin_url}/api/v1/admin/channels/ch-orphan%2Fid"])

            # Case 3: unexpected exception mid-handshake cleans up active sync channel immediately.
            calls3: list[tuple[str, str]] = []

            def create_then_delete(method, url, body=None, timeout=10.0, bearer_token=None):
                calls3.append((method, url))
                if method == "POST":
                    return 201, {"id": "ch-exc-99"}
                return 204, None

            win_gate.rest_json = create_then_delete
            fake_stdin3 = io.StringIO()
            fake_stdout3 = io.StringIO(
                'READY_FOR_CHANNEL_SYNC:{"root_id":"root","channel_name":"qa-sync-exc"}\n'
                'READY_FOR_SFU:not-valid-json\n'
            )
            with self.assertRaises(json.JSONDecodeError):
                win_gate.drive_probe_io(
                    stdout_stream=fake_stdout3,
                    stdin_stream=fake_stdin3,
                    timeout=30,
                    admin_url=admin_url,
                    admin_token=secret_token,
                    on_ready_for_sfu=lambda _info: win_gate.CheckResult("W-M1", "Mic", False, "n/a"),
                )
            self.assertEqual(
                calls3,
                [
                    ("POST", f"{admin_url}/api/v1/admin/channels"),
                    ("DELETE", f"{admin_url}/api/v1/admin/channels/ch-exc-99"),
                ],
            )
        finally:
            win_gate.rest_json = orig_rest_json

    def test_win_cli_rejects_negative_crash_lookback_hours(self) -> None:
        res = subprocess.run(
            [
                sys.executable,
                "-B",
                str(WIN_SCRIPT),
                "--win-host",
                "dummy",
                "--win-dir",
                r"C:\qa",
                "--crash-lookback-hours",
                "-2",
            ],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertEqual(res.returncode, 2)
        self.assertIn("--crash-lookback-hours", res.stderr)

    def _create_fake_macos_app(self, root: pathlib.Path, script_body: str) -> pathlib.Path:
        app_dir = root / "Mumbo.app"
        exe = app_dir / "Contents" / "MacOS" / "MumboApp"
        exe.parent.mkdir(parents=True, exist_ok=True)
        exe.write_text(script_body, encoding="utf-8")
        exe.chmod(0o755)
        return app_dir

    def test_gate_macos_launch_clean_exit_and_sigkill_timeout_failure(self) -> None:
        with tempfile.TemporaryDirectory() as tmp:
            tmp_path = pathlib.Path(tmp)
            clean_app = self._create_fake_macos_app(
                tmp_path / "clean",
                f"#!{sys.executable}\nimport signal, sys, time\n"
                "signal.signal(signal.SIGTERM, lambda *_: sys.exit(0))\n"
                "while True: time.sleep(0.05)\n",
            )
            res_ok = gate.gate_macos_launch(str(clean_app), False)
            self.assertEqual(res_ok.status, "PASS", res_ok.detail)
            self.assertIn("terminated cleanly", res_ok.detail)

            hung_app = self._create_fake_macos_app(
                tmp_path / "hung",
                f"#!{sys.executable}\nimport signal, time\n"
                "signal.signal(signal.SIGTERM, signal.SIG_IGN)\n"
                "while True: time.sleep(0.05)\n",
            )
            res_fail = gate.gate_macos_launch(str(hung_app), False)
            self.assertEqual(res_fail.status, "FAIL", res_fail.detail)
            self.assertIn("SIGKILL", res_fail.detail)
            self.assertIn("3.0s", res_fail.detail)

    def test_gate_daily_use_smoke_happy_path_and_cleanup(self) -> None:
        state: dict[str, object] = {
            "users": {},
            "access_to_user": {},
            "refresh_to_user": {},
            "join_to_user": {},
            "attachments": {},
            "channel_messages": {},
            "dms": {},
            "events": [],
            "counter": 0,
            "lock": threading.Lock(),
        }
        admin_tok = "admin-smoke-secret-989"

        class MockSmokeHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args) -> None:  # noqa: A002
                pass

            def _send_json(self, code: int, payload: dict) -> None:
                raw = json.dumps(payload).encode("utf-8")
                self.send_response(code)
                self.send_header("Content-Type", "application/json")
                self.send_header("Content-Length", str(len(raw)))
                self.end_headers()
                self.wfile.write(raw)

            def _read_bytes(self) -> bytes:
                length = int(self.headers.get("Content-Length", "0"))
                return self.rfile.read(length) if length > 0 else b""

            def _bearer(self) -> str:
                auth = self.headers.get("Authorization", "")
                return auth[7:].strip() if auth.lower().startswith("bearer ") else ""

            def do_GET(self) -> None:  # noqa: N802
                path = urllib.parse.urlparse(self.path).path
                if path == "/api/v1/server":
                    self._send_json(200, {"root_channel_id": "root-qa", "allow_local_accounts": True})
                    return
                if path.startswith("/api/v1/attachments/"):
                    tok = self._bearer()
                    if tok not in state["join_to_user"]:
                        self._send_json(401, {"error": {"code": "unauthorized"}})
                        return
                    att_id = urllib.parse.unquote(path.split("/api/v1/attachments/", 1)[1])
                    blob = state["attachments"].get(att_id)
                    if blob is None:
                        self._send_json(404, {"error": {"code": "not_found"}})
                        return
                    self.send_response(200)
                    self.send_header("Content-Type", "image/png")
                    self.send_header("Content-Length", str(len(blob)))
                    self.end_headers()
                    self.wfile.write(blob)
                    return
                if path == "/api/v1/channels/root-qa/messages":
                    if self._bearer() not in state["join_to_user"]:
                        self._send_json(401, {"error": {"code": "unauthorized"}})
                        return
                    self._send_json(200, {"messages": list(state["channel_messages"].values()), "has_more": False})
                    return
                if path.startswith("/api/v1/direct-messages/"):
                    tok = self._bearer()
                    if tok not in state["join_to_user"]:
                        self._send_json(401, {"error": {"code": "unauthorized"}})
                        return
                    self._send_json(200, {"messages": list(state["dms"].values()), "has_more": False})
                    return
                self._send_json(404, {"error": {"code": "not_found"}})

            def do_POST(self) -> None:  # noqa: N802
                path = urllib.parse.urlparse(self.path).path
                raw = self._read_bytes()
                if path == "/api/v1/attachments":
                    if self._bearer() not in state["join_to_user"]:
                        self._send_json(401, {"error": {"code": "unauthorized"}})
                        return
                    if not raw.startswith(b"\x89PNG\r\n\x1a\n"):
                        self._send_json(415, {"error": {"code": "unsupported_media_type"}})
                        return
                    att_id = "att_" + "a" * 32
                    state["attachments"][att_id] = raw
                    state["events"].append(("upload_att", att_id))
                    self._send_json(201, {"id": att_id, "mime_type": "image/png", "width": 1, "height": 1, "size_bytes": len(raw)})
                    return

                payload = json.loads(raw.decode("utf-8")) if raw else {}
                if path == "/api/v1/auth/session":
                    assert payload.get("mode") == "local_register"
                    assert len(payload.get("password", "")) >= 8
                    with state["lock"]:
                        state["counter"] = int(state["counter"]) + 1
                        idx = state["counter"]
                    uid = f"usr_smoke_{idx}"
                    atok = f"mbs_init_{idx}"
                    rtok = f"mbr_init_{idx}"
                    state["users"][uid] = payload["username"]
                    state["access_to_user"][atok] = uid
                    state["refresh_to_user"][rtok] = uid
                    state["events"].append(("register", uid))
                    self._send_json(
                        201,
                        {
                            "user": {"user_id": uid, "display_name": payload["display_name"]},
                            "access_token": atok,
                            "refresh_token": rtok,
                        },
                    )
                    return
                if path == "/api/v1/auth/refresh":
                    old_r = payload.get("refresh_token", "")
                    uid = state["refresh_to_user"].pop(old_r, None)
                    if not uid:
                        self._send_json(401, {"error": {"code": "invalid_refresh"}})
                        return
                    new_a = f"mbs_rot_{uid}"
                    new_r = f"mbr_rot_{uid}"
                    state["access_to_user"][new_a] = uid
                    state["refresh_to_user"][new_r] = uid
                    state["events"].append(("refresh", uid))
                    self._send_json(200, {"user": {"user_id": uid}, "access_token": new_a, "refresh_token": new_r})
                    return
                if path == "/api/v1/channels/root-qa/token":
                    uid = state["access_to_user"].get(self._bearer())
                    if not uid:
                        self._send_json(401, {"error": {"code": "unauthorized"}})
                        return
                    jtok = f"jwt_join_{uid}"
                    state["join_to_user"][jtok] = uid
                    state["events"].append(("token", uid))
                    self._send_json(200, {"token": jtok, "identity": uid})
                    return
                if path == "/api/v1/channels/root-qa/messages":
                    uid = state["join_to_user"].get(self._bearer())
                    if not uid:
                        self._send_json(401, {"error": {"code": "unauthorized"}})
                        return
                    mid = "msg_ch_1"
                    state["channel_messages"][mid] = {"id": mid, "body": payload.get("body", ""), "attachment_ids": payload.get("attachment_ids", [])}
                    state["events"].append(("post_ch_msg", mid))
                    self._send_json(201, {"message": state["channel_messages"][mid], "deduplicated": False})
                    return
                if path.startswith("/api/v1/direct-messages/"):
                    uid = state["join_to_user"].get(self._bearer())
                    if not uid:
                        self._send_json(401, {"error": {"code": "unauthorized"}})
                        return
                    did = "msg_dm_1"
                    state["dms"][did] = {"id": did, "body": payload.get("body", "")}
                    state["events"].append(("post_dm", did))
                    self._send_json(201, {"message": state["dms"][did], "deduplicated": False})
                    return
                if path == "/api/v1/auth/logout":
                    tok = self._bearer()
                    uid = state["access_to_user"].get(tok)
                    state["events"].append(("logout", uid or "unknown"))
                    self.send_response(204)
                    self.end_headers()
                    return
                self._send_json(404, {"error": {"code": "not_found"}})

            def do_DELETE(self) -> None:  # noqa: N802
                path = urllib.parse.urlparse(self.path).path
                if self._bearer() not in state["join_to_user"]:
                    self._send_json(401, {"error": {"code": "unauthorized"}})
                    return
                if path == "/api/v1/channels/root-qa/messages/msg_ch_1":
                    state["channel_messages"].pop("msg_ch_1", None)
                    state["events"].append(("delete_ch_msg", "msg_ch_1"))
                    self._send_json(200, {"message": {"id": "msg_ch_1"}, "deleted": True, "already_deleted": False})
                    return
                if path.startswith("/api/v1/direct-messages/") and path.endswith("/messages/msg_dm_1"):
                    state["dms"].pop("msg_dm_1", None)
                    state["events"].append(("delete_dm", "msg_dm_1"))
                    self._send_json(200, {"message": {"id": "msg_dm_1"}, "deleted": True, "already_deleted": False})
                    return
                self._send_json(404, {"error": {"code": "not_found"}})

            def do_PATCH(self) -> None:  # noqa: N802
                path = urllib.parse.urlparse(self.path).path
                if path.startswith("/api/v1/admin/users/"):
                    if self._bearer() != admin_tok:
                        self._send_json(401, {"error": {"code": "unauthorized"}})
                        return
                    payload = json.loads(self._read_bytes().decode("utf-8"))
                    uid = urllib.parse.unquote(path.split("/api/v1/admin/users/", 1)[1])
                    if payload.get("status") == "deactivated":
                        state["events"].append(("deactivate", uid))
                    self._send_json(200, {"id": uid, "status": payload.get("status")})
                    return
                self._send_json(404, {"error": {"code": "not_found"}})

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockSmokeHandler)
        thread = threading.Thread(target=server.serve_forever, daemon=True)
        thread.start()
        base_url = f"http://127.0.0.1:{server.server_address[1]}"
        try:
            res = gate.gate_daily_use_smoke(base_url, admin_url=base_url, admin_token=admin_tok)
        finally:
            server.shutdown()
            server.server_close()

        self.assertEqual(res.status, "PASS", res.detail)
        self.assertEqual(res.tier, "Tier A")
        self.assertNotIn("mbs_", res.detail)
        self.assertNotIn("mbr_", res.detail)
        self.assertNotIn("jwt_join_", res.detail)
        self.assertNotIn(admin_tok, res.detail)

        events = state["events"]
        self.assertIn(("refresh", "usr_smoke_1"), events)
        self.assertIn(("upload_att", "att_" + "a" * 32), events)
        self.assertIn(("delete_ch_msg", "msg_ch_1"), events)
        self.assertIn(("delete_dm", "msg_dm_1"), events)
        self.assertIn(("logout", "usr_smoke_1"), events)
        self.assertIn(("logout", "usr_smoke_2"), events)
        self.assertIn(("deactivate", "usr_smoke_1"), events)
        self.assertIn(("deactivate", "usr_smoke_2"), events)

    def test_gate_daily_use_smoke_skip_and_fail_redaction(self) -> None:
        res_skip_flag = gate.gate_daily_use_smoke("http://127.0.0.1:1", skip=True)
        self.assertEqual(res_skip_flag.status, "SKIP")

        leaked_tok = "mbs_should_never_leak_12345"
        mode = {"allow_local": False, "fail_refresh": False}
        logouts: list[str] = []

        class EdgeSmokeHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args) -> None:  # noqa: A002
                pass

            def _send(self, code: int, body: bytes, ctype: str = "application/json") -> None:
                self.send_response(code)
                self.send_header("Content-Type", ctype)
                self.send_header("Content-Length", str(len(body)))
                self.end_headers()
                self.wfile.write(body)

            def do_GET(self) -> None:  # noqa: N802
                if self.path == "/api/v1/server":
                    self._send(200, json.dumps({"root_channel_id": "root", "allow_local_accounts": mode["allow_local"]}).encode())
                    return
                self._send(404, b"{}")

            def do_POST(self) -> None:  # noqa: N802
                length = int(self.headers.get("Content-Length", "0"))
                _ = self.rfile.read(length) if length else b""
                if self.path == "/api/v1/auth/session":
                    self._send(
                        201,
                        json.dumps(
                            {
                                "user": {"user_id": "usr_1"},
                                "access_token": leaked_tok,
                                "refresh_token": "mbr_should_never_leak_12345",
                            }
                        ).encode(),
                    )
                    return
                if self.path == "/api/v1/auth/refresh" and mode["fail_refresh"]:
                    # Echo sensitive token in plain text error to verify redaction.
                    self._send(500, f"boom {leaked_tok} mbr_should_never_leak_12345".encode(), "text/plain")
                    return
                if self.path == "/api/v1/auth/logout":
                    logouts.append(self.headers.get("Authorization", ""))
                    self.send_response(204)
                    self.end_headers()
                    return
                self._send(404, b"{}")

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), EdgeSmokeHandler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        base_url = f"http://127.0.0.1:{server.server_address[1]}"
        try:
            res_disabled = gate.gate_daily_use_smoke(base_url)
            self.assertEqual(res_disabled.status, "SKIP")
            self.assertIn("allow_local_accounts", res_disabled.detail)

            mode["allow_local"] = True
            mode["fail_refresh"] = True
            res_fail = gate.gate_daily_use_smoke(base_url)
            self.assertEqual(res_fail.status, "FAIL")
            self.assertNotIn(leaked_tok, res_fail.detail)
            self.assertNotIn("mbr_should_never_leak_12345", res_fail.detail)
            self.assertIn("[REDACTED]", res_fail.detail)
            self.assertEqual(len(logouts), 2)
        finally:
            server.shutdown()
            server.server_close()

    def _sample_manifest(self) -> dict:
        return {
            "schema_version": 1,
            "channel": "stable",
            "version": "1.2.3",
            "tag": "v1.2.3",
            "generated_at": "2026-12-30T00:00:00Z",
            "artifacts": [
                {
                    "platform": "macos",
                    "arch": "universal",
                    "format": "dmg",
                    "install_mode": "in_app_replace",
                    "url": "https://releases.example.com/mumbo-macos-universal.dmg",
                    "filename": "mumbo-macos-universal.dmg",
                    "sha256": "1" * 64,
                    "size_bytes": 1024,
                },
                {
                    "platform": "linux",
                    "arch": "x64",
                    "format": "tar_gz",
                    "install_mode": "in_app_replace",
                    "url": "https://releases.example.com/mumbo-linux-x64.tar.gz",
                    "filename": "mumbo-linux-x64.tar.gz",
                    "sha256": "2" * 64,
                    "size_bytes": 2048,
                },
                {
                    "platform": "ios",
                    "arch": "universal",
                    "format": "release_link",
                    "install_mode": "external_release_link",
                    "url": "https://releases.example.com/ios-release",
                },
            ],
        }

    def test_gate_ota_manifest_schema_platforms_and_sha256sums(self) -> None:
        self.assertEqual(gate.gate_ota_manifest(None).status, "SKIP")

        with tempfile.TemporaryDirectory() as tmp:
            root = pathlib.Path(tmp)
            manifest_file = root / "update-manifest.json"
            sums_file = root / "SHA256SUMS"
            manifest = self._sample_manifest()
            manifest_file.write_text(json.dumps(manifest), encoding="utf-8")
            sums_file.write_text(
                f"{'1' * 64}  mumbo-macos-universal.dmg\n"
                f"{'2' * 64} *mumbo-linux-x64.tar.gz\n",
                encoding="utf-8",
            )

            res_ok = gate.gate_ota_manifest(
                str(manifest_file),
                sha256sums_path=str(sums_file),
                require_platforms="macos,linux,ios",
            )
            self.assertEqual(res_ok.status, "PASS", res_ok.detail)
            self.assertIn("SHA256SUMS verified (2)", res_ok.detail)

            ios_only_manifest = root / "ios-only.json"
            ios_only = self._sample_manifest()
            ios_only["artifacts"] = [a for a in ios_only["artifacts"] if a["platform"] == "ios"]
            ios_only_manifest.write_text(json.dumps(ios_only), encoding="utf-8")
            res_ios_only = gate.gate_ota_manifest(str(ios_only_manifest), sha256sums_path=str(sums_file))
            self.assertEqual(res_ios_only.status, "PASS", res_ios_only.detail)
            self.assertIn("SHA256SUMS skipped (no downloadable artifacts)", res_ios_only.detail)

            res_missing_plat = gate.gate_ota_manifest(
                str(manifest_file),
                require_platforms="macos,windows,android",
            )
            self.assertEqual(res_missing_plat.status, "FAIL")
            self.assertIn("windows", res_missing_plat.detail)
            self.assertIn("android", res_missing_plat.detail)

            bad_sums = root / "SHA256SUMS.bad"
            bad_sums.write_text(f"{'f' * 64}  mumbo-macos-universal.dmg\n", encoding="utf-8")
            res_bad_sums = gate.gate_ota_manifest(str(manifest_file), sha256sums_path=str(bad_sums))
            self.assertEqual(res_bad_sums.status, "FAIL")
            self.assertIn("SHA-256 mismatch", res_bad_sums.detail)
            self.assertIn("missing SHA256SUMS entry for mumbo-linux-x64.tar.gz", res_bad_sums.detail)

            empty_manifest = root / "empty.json"
            bad_data = self._sample_manifest()
            bad_data["artifacts"] = []
            empty_manifest.write_text(json.dumps(bad_data), encoding="utf-8")
            self.assertEqual(gate.gate_ota_manifest(str(empty_manifest)).status, "FAIL")

            missing_file = root / "nope.json"
            self.assertEqual(gate.gate_ota_manifest(str(missing_file)).status, "FAIL")

    def test_gate_ota_manifest_url_reachability_head_range_fallback(self) -> None:
        url_modes = {
            "/mumbo-macos-universal.dmg": "head_200",
            "/mumbo-linux-x64.tar.gz": "head_405_get_206",
            "/ios-release": "head_200",
        }
        seen_ranges: list[str | None] = []
        redirect_targets: list[str] = []
        ssrf_trap_hits: list[str] = []

        class MockAssetHandler(http.server.BaseHTTPRequestHandler):
            def log_message(self, format: str, *args) -> None:  # noqa: A002
                pass

            def do_HEAD(self) -> None:  # noqa: N802
                if self.path == "/ssrf-trap":
                    ssrf_trap_hits.append("HEAD")
                    self.send_response(200)
                    self.end_headers()
                    return
                mode = url_modes.get(self.path, "404")
                if mode == "head_200":
                    self.send_response(200)
                elif mode == "head_405_get_206":
                    self.send_response(405)
                elif mode == "head_302":
                    target = redirect_targets[-1]
                    self.send_response(302)
                    self.send_header("Location", target)
                else:
                    self.send_response(404)
                self.end_headers()

            def do_GET(self) -> None:  # noqa: N802
                if self.path == "/ssrf-trap":
                    ssrf_trap_hits.append("GET")
                    self.send_response(200)
                    self.end_headers()
                    return
                seen_ranges.append(self.headers.get("Range"))
                mode = url_modes.get(self.path, "404")
                if mode == "head_405_get_206" and self.headers.get("Range") == "bytes=0-0":
                    self.send_response(206)
                    self.send_header("Content-Length", "1")
                    self.end_headers()
                    self.wfile.write(b"x")
                    return
                self.send_response(404)
                self.end_headers()

        server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), MockAssetHandler)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        port = server.server_address[1]
        real_manifest_opener = gate.MANIFEST_URL_OPENER
        real_getaddrinfo = gate.socket.getaddrinfo
        no_redirect_local_opener = urllib.request.build_opener(
            urllib.request.ProxyHandler({}),
            gate._NoRedirectHandler(),
        )

        class LoopbackRedirectOpener:
            def open(self, req: urllib.request.Request, timeout: float = 5.0):
                parsed = urllib.parse.urlparse(req.full_url)
                local_req = urllib.request.Request(
                    f"http://127.0.0.1:{port}{parsed.path}",
                    headers=dict(req.header_items()),
                    method=req.get_method(),
                )
                return no_redirect_local_opener.open(local_req, timeout=timeout)

        def fake_public_dns(host, port_num, family=0, type=0, proto=0, flags=0):  # noqa: A002
            if host == "releases.example.com":
                return [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", port_num))]
            return real_getaddrinfo(host, port_num, family, type, proto, flags)

        with tempfile.TemporaryDirectory() as tmp:
            manifest_file = pathlib.Path(tmp) / "update-manifest.json"
            manifest_file.write_text(json.dumps(self._sample_manifest()), encoding="utf-8")
            try:
                gate.MANIFEST_URL_OPENER = LoopbackRedirectOpener()
                gate.socket.getaddrinfo = fake_public_dns
                res_ok = gate.gate_ota_manifest(str(manifest_file), check_urls=True)
                self.assertEqual(res_ok.status, "PASS", res_ok.detail)
                self.assertEqual(seen_ranges, ["bytes=0-0"])

                # 302 redirect to loopback or link-local metadata must NOT be followed.
                for target in (f"http://127.0.0.1:{port}/ssrf-trap", "http://169.254.169.254/latest/meta-data/"):
                    redirect_targets.append(target)
                    url_modes["/mumbo-macos-universal.dmg"] = "head_302"
                    ok_302, msg_302 = gate._check_manifest_url_reachable(
                        "https://releases.example.com/mumbo-macos-universal.dmg"
                    )
                    self.assertTrue(ok_302, msg_302)
                    self.assertEqual(msg_302, "HTTP 302")
                self.assertEqual(ssrf_trap_hits, [])

                url_modes["/mumbo-macos-universal.dmg"] = "head_200"
                url_modes["/mumbo-linux-x64.tar.gz"] = "404"
                res_404 = gate.gate_ota_manifest(str(manifest_file), check_urls=True)
                self.assertEqual(res_404.status, "FAIL", res_404.detail)
                self.assertIn("404", res_404.detail)
                # Ensure HTTP 404 on HEAD did NOT trigger a GET fallback.
                self.assertEqual(seen_ranges, ["bytes=0-0"])
            finally:
                gate.MANIFEST_URL_OPENER = real_manifest_opener
                gate.socket.getaddrinfo = real_getaddrinfo
                server.shutdown()
                server.server_close()

    def test_gate_ota_manifest_url_ssrf_blocks_non_public_targets(self) -> None:
        self.assertIsNone(gate._NoRedirectHandler().redirect_request(None, None, 302, "Found", {}, "http://127.0.0.1/"))
        self.assertTrue(any(type(h) is gate._NoRedirectHandler for h in gate.MANIFEST_URL_OPENER.handlers))
        self.assertFalse(any(type(h) is urllib.request.HTTPRedirectHandler for h in gate.MANIFEST_URL_OPENER.handlers))
        self.assertFalse(any(isinstance(h, urllib.request.ProxyHandler) for h in gate.MANIFEST_URL_OPENER.handlers))

        opened_urls: list[str] = []

        class FailingOpener:
            def open(self, req: urllib.request.Request, timeout: float = 5.0):
                opened_urls.append(req.full_url)
                raise AssertionError(f"SSRF target must not be opened: {req.full_url}")

        blocked_urls = [
            "http://releases.example.com/mumbo.dmg",
            "https://localhost/mumbo.dmg",
            "https://sub.localhost./mumbo.dmg",
            "https://127.0.0.1/mumbo.dmg",
            "https://169.254.169.254/latest/meta-data/",
            "https://10.0.0.1/mumbo.dmg",
            "https://[::1]/mumbo.dmg",
            "https://[::ffff:127.0.0.1]/mumbo.dmg",
            "https://[fe80::1%25eth0]/mumbo.dmg",
            "https://user:pass@releases.example.com/mumbo.dmg",
        ]
        for bad_url in blocked_urls:
            ok, msg = gate._check_manifest_url_reachable(
                bad_url,
                opener=FailingOpener(),
                resolver=lambda _h, p, type=0: [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", p))],
            )
            self.assertFalse(ok, f"Expected SSRF block for {bad_url}, got PASS: {msg}")

        # DNS resolving to private IP or mixed public+private IPs or NXDOMAIN must fail closed.
        dns_cases = [
            lambda _h, p, type=0: [(socket.AF_INET, socket.SOCK_STREAM, 6, "", ("10.0.0.5", p))],
            lambda _h, p, type=0: [
                (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("93.184.216.34", p)),
                (socket.AF_INET, socket.SOCK_STREAM, 6, "", ("169.254.169.254", p)),
            ],
            lambda _h, _p, type=0: (_ for _ in ()).throw(socket.gaierror("name not resolved")),
        ]
        for res_fn in dns_cases:
            ok, msg = gate._check_manifest_url_reachable(
                "https://releases.example.com/mumbo.dmg",
                opener=FailingOpener(),
                resolver=res_fn,
            )
            self.assertFalse(ok, msg)

        # gate_ota_manifest with syntactically valid https://127.0.0.1 URL must fail before opening.
        real_manifest_opener = gate.MANIFEST_URL_OPENER
        with tempfile.TemporaryDirectory() as tmp:
            bad_manifest = self._sample_manifest()
            bad_manifest["artifacts"][0]["url"] = "https://127.0.0.1/mumbo-macos-universal.dmg"
            mf = pathlib.Path(tmp) / "bad-ssrf.json"
            mf.write_text(json.dumps(bad_manifest), encoding="utf-8")
            try:
                gate.MANIFEST_URL_OPENER = FailingOpener()
                res = gate.gate_ota_manifest(str(mf), check_urls=True)
            finally:
                gate.MANIFEST_URL_OPENER = real_manifest_opener
            self.assertEqual(res.status, "FAIL", res.detail)
            self.assertIn("non-global IP literal forbidden", res.detail)

        self.assertEqual(opened_urls, [])


def _decode_encoded_ps(cmd: str, input_text: str | None = None) -> str:
    prefix = "powershell -NoProfile -NonInteractive -EncodedCommand "
    assert cmd.startswith(prefix), f"Unexpected PowerShell command wrapper: {cmd!r}"
    assert len(cmd) < 8000, f"SSH PowerShell command exceeds cmd.exe limit: {len(cmd)}"
    if input_text is not None:
        loader = base64.b64decode(cmd[len(prefix) :]).decode("utf-16le")
        assert "FromBase64String([Console]::In.ReadToEnd())" in loader
        assert "[Console]::OutputEncoding=[System.Text.UTF8Encoding]::new($false)" in loader
        return base64.b64decode(input_text).decode("utf-16le")
    return base64.b64decode(cmd[len(prefix) :]).decode("utf-16le")


class WindowsGuiStartupGateTests(unittest.TestCase):
    def test_ps_escaping_and_paths_with_spaces_and_quotes(self) -> None:
        win_dir = r"C:\Users\O'Brien\QA Builds\Mumbo Preview; $(calc)"
        self.assertEqual(
            win_gate.ps_single_quote(win_dir),
            "'C:\\Users\\O''Brien\\QA Builds\\Mumbo Preview; $(calc)'",
        )
        # PowerShell curly single quotes (\u2018-\u201b) must also be doubled.
        self.assertEqual(
            win_gate.ps_single_quote("a\u2018b\u2019c\u201ad\u201be"),
            "'a\u2018\u2018b\u2019\u2019c\u201a\u201ad\u201b\u201be'",
        )
        probe_ps = win_gate.build_gui_probe_ps(
            win_dir,
            "MumboQA-GUI-deadbeef",
            settle_seconds=8.0,
            sample_seconds=2.0,
        )
        self.assertIn("$winDir = 'C:\\Users\\O''Brien\\QA Builds\\Mumbo Preview; $(calc)'", probe_ps)
        self.assertIn("-LogonType Interactive", probe_ps)
        self.assertIn("-RunLevel Limited", probe_ps)
        self.assertIn("Test-Path -LiteralPath $exePath", probe_ps)
        self.assertIn("Id = 1000, 1002, 1026", probe_ps)
        self.assertIn("Start-Sleep -Milliseconds 8000", probe_ps)
        self.assertIn("Start-Sleep -Milliseconds 2000", probe_ps)
        # PowerShell-side finally must clean up even if the second SSH call drops.
        self.assertIn("} finally {", probe_ps)
        self.assertIn("Stop-ScheduledTask -TaskName $taskName", probe_ps)
        self.assertIn("Unregister-ScheduledTask -TaskName $taskName -Confirm:$false", probe_ps)
        # t=0 sampling, WaitReason, and per-event parsing must be guarded individually.
        self.assertIn("$sampleReady = $false", probe_ps)
        self.assertIn("foreach ($ev in $rawEvents)", probe_ps)
        self.assertIn("if ($tstate -eq 'Wait') { $wr = [string]$th.WaitReason }", probe_ps)
        # Ensure script never gates failure on MainWindowHandle == 0.
        self.assertNotIn("MainWindowHandle -eq 0", probe_ps)

        cleanup_ps = win_gate.build_gui_cleanup_ps(
            win_dir,
            "MumboQA-GUI-deadbeef",
            pid=4242,
            exclude_pids=[101],
        )
        self.assertIn("$winDir = 'C:\\Users\\O''Brien\\QA Builds\\Mumbo Preview; $(calc)'", cleanup_ps)
        self.assertIn("Stop-ScheduledTask -TaskName $taskName", cleanup_ps)
        self.assertIn("Stop-Process -Id $targetPid -Force", cleanup_ps)
        self.assertIn("Unregister-ScheduledTask -TaskName $taskName -Confirm:$false", cleanup_ps)
        self.assertIn("$targetPid = 4242", cleanup_ps)
        self.assertIn("$excludePids = @(101)", cleanup_ps)

        # When exclude_pids is None (unknown snapshot), fallback cleanup must NOT sweep by path.
        cleanup_unknown = win_gate.build_gui_cleanup_ps(
            win_dir,
            "MumboQA-GUI-deadbeef",
            pid=None,
            exclude_pids=None,
        )
        self.assertNotIn("Get-CimInstance Win32_Process", cleanup_unknown)
        self.assertIn("Stop-ScheduledTask -TaskName $taskName", cleanup_unknown)
        self.assertIn("Unregister-ScheduledTask -TaskName $taskName -Confirm:$false", cleanup_unknown)

        loader_cmd, payload = win_gate.encode_ps_stdin_call(probe_ps)
        self.assertLess(len(loader_cmd), 1000)
        self.assertEqual(_decode_encoded_ps(loader_cmd, payload), probe_ps)
        self.assertLess(len(win_gate.encode_ps_command(cleanup_ps)), 8000)

        # Forward slashes must be normalized to backslashes so Win32_Process.ExecutablePath -ieq matches.
        self.assertEqual(win_gate.clean_win_dir("C:/QA Builds/Mumbo Preview/"), r"C:\QA Builds\Mumbo Preview")
        self.assertEqual(win_gate.clean_win_dir("C:/"), "C:\\")
        self.assertEqual(win_gate.clean_win_dir(r"\\server\share\Mumbo/"), r"\\server\share\Mumbo")
        slash_ps = win_gate.build_gui_probe_ps("C:/QA Builds/Mumbo Preview/", "MumboQA-GUI-deadbeef")
        self.assertIn(r"$winDir = 'C:\QA Builds\Mumbo Preview'", slash_ps)

    def test_evaluate_cpu_spin_hang_fails_with_diagnostics(self) -> None:
        sample = {
            "launched": True,
            "running": True,
            "pid": 9124,
            "session_id": 1,
            "main_window_handle": 0,
            "cpu_delta_ms": 1950.0,
            "sample_window_ms": 2000.0,
            "top_threads": [
                {"id": 333, "cpu_delta_ms": 12.0, "total_cpu_ms": 80.0, "thread_state": "Wait", "wait_reason": "UserRequest"},
                {"id": 111, "cpu_delta_ms": 1920.5, "total_cpu_ms": 9410.0, "thread_state": "Running", "wait_reason": ""},
                {"id": 222, "cpu_delta_ms": 18.0, "total_cpu_ms": 110.0, "thread_state": "Wait", "wait_reason": "Executive"},
            ],
            "events": [],
            "launch_time_utc": "2026-12-31T06:00:00.0000000Z",
        }
        res = win_gate.evaluate_gui_startup_sample(
            sample,
            r"C:\QA\Mumbo Preview",
            cpu_spin_threshold_ms=1500.0,
        )
        self.assertEqual(res.code, "W-U0b")
        self.assertFalse(res.passed)
        self.assertIn("PID=9124", res.detail)
        self.assertIn("SessionId=1", res.detail)
        self.assertIn("1950ms/2000ms", res.detail)
        self.assertIn("tid=111 cpu_delta=1920ms", res.detail)
        self.assertLess(res.detail.index("tid=111"), res.detail.index("tid=222"))

    def test_evaluate_healthy_idle_with_zero_hwnd_passes(self) -> None:
        for cpu_delta in (0.0, 150.0, 1499.0):
            sample = {
                "launched": True,
                "running": True,
                "pid": 4321,
                "session_id": 2,
                "main_window_handle": 0,
                "cpu_start_ms": 500.0,
                "cpu_end_ms": 500.0 + cpu_delta,
                "sample_window_ms": 2000.0,
                "top_threads": [
                    {
                        "id": 7,
                        "cpu_delta_ms": cpu_delta,
                        "total_cpu_ms": 500.0 + cpu_delta,
                        "thread_state": "Wait",
                        "wait_reason": "UserRequest",
                    }
                ],
                "events": [],
                "launch_time_utc": "2026-12-31T06:00:00Z",
            }
            res = win_gate.evaluate_gui_startup_sample(
                sample,
                r"C:\QA\Mumbo Preview",
                cpu_spin_threshold_ms=1500.0,
            )
            self.assertTrue(res.passed, f"Expected pass for cpu_delta={cpu_delta}: {res.detail}")
            self.assertIn("hwnd=0 (informational)", res.detail)

        # Exact threshold (1500ms / 2s) must fail.
        boundary_sample = {
            "launched": True,
            "running": True,
            "pid": 4321,
            "session_id": 2,
            "main_window_handle": 0,
            "cpu_delta_ms": 1500.0,
            "sample_window_ms": 2000.0,
            "top_threads": [],
            "events": [],
            "launch_time_utc": "2026-12-31T06:00:00Z",
        }
        self.assertFalse(
            win_gate.evaluate_gui_startup_sample(
                boundary_sample,
                r"C:\QA\Mumbo Preview",
                cpu_spin_threshold_ms=1500.0,
            ).passed
        )

    def test_evaluate_early_exit_session_zero_and_launch_error_fail(self) -> None:
        win_dir = r"C:\QA\Mumbo Preview"
        exited = {
            "launched": True,
            "running": False,
            "pid": 777,
            "exit_code": -1073741819,
            "launch_time_utc": "2026-12-31T06:00:00Z",
            "events": [
                {
                    "id": 1000,
                    "time_created": "2026-12-31T06:00:02.1234567Z",
                    "provider": "Application Error",
                    "message": r"Faulting application path: C:\QA\Mumbo Preview\Mumbo.Windows.exe",
                    "properties": [],
                }
            ],
        }
        res_exit = win_gate.evaluate_gui_startup_sample(exited, win_dir)
        self.assertFalse(res_exit.passed)
        self.assertIn("exited early", res_exit.detail)
        self.assertIn("Id=1000", res_exit.detail)

        sess0 = {
            "launched": True,
            "running": True,
            "pid": 888,
            "session_id": 0,
            "main_window_handle": 0,
            "cpu_delta_ms": 10.0,
            "sample_window_ms": 2000.0,
            "events": [],
        }
        res_s0 = win_gate.evaluate_gui_startup_sample(sess0, win_dir)
        self.assertFalse(res_s0.passed)
        self.assertIn("SessionId=0", res_s0.detail)

        launch_err = {"launched": False, "launch_error": "Access is denied.", "events": []}
        res_err = win_gate.evaluate_gui_startup_sample(launch_err, win_dir)
        self.assertFalse(res_err.passed)
        self.assertIn("Access is denied.", res_err.detail)

        missing_cpu = {"launched": True, "running": True, "pid": 999, "session_id": 1, "events": []}
        self.assertFalse(win_gate.evaluate_gui_startup_sample(missing_cpu, win_dir).passed)

        for bad_cpu in (float("nan"), float("inf"), float("-inf"), "not-a-number"):
            bad_sample = {
                "launched": True,
                "running": True,
                "pid": 999,
                "session_id": 1,
                "main_window_handle": 0,
                "cpu_delta_ms": bad_cpu,
                "sample_window_ms": 2000.0,
                "events": [],
            }
            bad_res = win_gate.evaluate_gui_startup_sample(bad_sample, win_dir)
            self.assertFalse(bad_res.passed, f"Expected FAIL for cpu_delta_ms={bad_cpu!r}")

    def test_filter_app_events_scopes_ids_paths_and_timestamps(self) -> None:
        win_dir = r"C:\QA\Mumbo Preview"
        min_ts = datetime(2026, 12, 31, 6, 0, 0, tzinfo=timezone.utc)
        events = [
            # Valid 1000 matching win_dir (mixed slashes + lowercase + 7-digit ticks)
            {
                "id": 1000,
                "time_created": "2026-12-31T06:00:03.1234567Z",
                "provider": "Application Error",
                "message": "Faulting application path: c:/qa/mumbo preview/Mumbo.Windows.exe",
                "properties": [],
            },
            # Valid 1002 with Application Path in properties
            {
                "id": 1002,
                "time_created": "2026-12-31T06:00:05Z",
                "provider": "Application Hang",
                "message": "The program Mumbo.Windows.exe version 1.0.0.0 stopped interacting with Windows.",
                "properties": ["Mumbo.Windows.exe", r"C:\QA\Mumbo Preview\Mumbo.Windows.exe"],
            },
            # Valid 1026 .NET Runtime without directory path
            {
                "id": 1026,
                "time_created": "2026-12-31T06:00:06+00:00",
                "provider": ".NET Runtime",
                "message": "Application: Mumbo.Windows.exe\nDescription: The process was terminated due to an unhandled exception.",
                "properties": [],
            },
            # Ignored: stale timestamp
            {
                "id": 1002,
                "time_created": "2026-12-31T05:59:59.9999999Z",
                "provider": "Application Hang",
                "message": r"Application Path: C:\QA\Mumbo Preview\Mumbo.Windows.exe",
                "properties": [],
            },
            # Ignored: unparseable timestamp
            {
                "id": 1002,
                "time_created": "not-a-timestamp",
                "provider": "Application Hang",
                "message": r"Application Path: C:\QA\Mumbo Preview\Mumbo.Windows.exe",
                "properties": [],
            },
            # Ignored: different directory (sibling prefix)
            {
                "id": 1000,
                "time_created": "2026-12-31T06:00:04Z",
                "provider": "Application Error",
                "message": r"Faulting application path: C:\QA\Mumbo Preview 2\Mumbo.Windows.exe",
                "properties": [],
            },
            # Ignored: 1002 referencing a different directory
            {
                "id": 1002,
                "time_created": "2026-12-31T06:00:04Z",
                "provider": "Application Hang",
                "message": "The program Mumbo.Windows.exe stopped interacting.\nApplication Path: C:\\Other\\Mumbo.Windows.exe",
                "properties": [],
            },
            # Ignored: 1000 without full path
            {
                "id": 1000,
                "time_created": "2026-12-31T06:00:04Z",
                "provider": "Application Error",
                "message": "Faulting application name: Mumbo.Windows.exe",
                "properties": [],
            },
            # Ignored: unrelated app
            {
                "id": 1002,
                "time_created": "2026-12-31T06:00:04Z",
                "provider": "Application Hang",
                "message": r"Application Path: C:\Windows\System32\notepad.exe",
                "properties": [],
            },
            # Ignored: lookalike exe name
            {
                "id": 1026,
                "time_created": "2026-12-31T06:00:04Z",
                "provider": ".NET Runtime",
                "message": "Application: FakeMumbo.Windows.exe",
                "properties": [],
            },
            # Ignored: unrelated event id
            {
                "id": 1001,
                "time_created": "2026-12-31T06:00:04Z",
                "provider": "Windows Error Reporting",
                "message": r"C:\QA\Mumbo Preview\Mumbo.Windows.exe",
                "properties": [],
            },
        ]
        matched = win_gate.filter_app_events(events, win_dir, min_ts)
        self.assertEqual([e["id"] for e in matched], [1000, 1002, 1026])

        # Idle CPU + matching Event ID 1002 must fail W-U0b.
        sample_hang = {
            "launched": True,
            "running": True,
            "pid": 555,
            "session_id": 1,
            "main_window_handle": 0,
            "cpu_delta_ms": 20.0,
            "sample_window_ms": 2000.0,
            "launch_time_utc": "2026-12-31T06:00:00Z",
            "events": [events[1]],
        }
        hang_res = win_gate.evaluate_gui_startup_sample(sample_hang, win_dir)
        self.assertFalse(hang_res.passed)
        self.assertIn("Id=1002", hang_res.detail)

        # Idle CPU + only stale/unrelated 1002 must pass W-U0b.
        sample_clean = dict(sample_hang, events=[events[3], events[6], events[8]])
        self.assertTrue(win_gate.evaluate_gui_startup_sample(sample_clean, win_dir).passed)

        # Idle CPU + matching .NET Runtime 1026 must fail W-U0b.
        sample_dotnet = dict(sample_hang, events=[events[2]])
        dotnet_res = win_gate.evaluate_gui_startup_sample(sample_dotnet, win_dir)
        self.assertFalse(dotnet_res.passed)
        self.assertIn("Id=1026", dotnet_res.detail)

        # properties joined with newlines must not let an earlier path property bleed into an unpathed 1026/1002.
        prop_bleed_ev = [
            {
                "id": 1026,
                "time_created": "2026-12-31T06:00:05Z",
                "provider": ".NET Runtime",
                "message": "Application: Mumbo.Windows.exe\nDescription: Unhandled exception.",
                "properties": [r"C:\Temp\helper", r"Mumbo.Windows.exe"],
            }
        ]
        self.assertEqual(len(win_gate.filter_app_events(prop_bleed_ev, win_dir, min_ts)), 1)

        # UNC path must NOT falsely match a drive-letter path sharing the tail segment.
        unc_dir = r"\\foo\Mumbo"
        drive_ev = [
            {
                "id": 1000,
                "time_created": "2026-12-31T06:00:05Z",
                "provider": "Application Error",
                "message": r"Faulting path: C:\foo\Mumbo\Mumbo.Windows.exe",
                "properties": [],
            }
        ]
        self.assertEqual(win_gate.filter_app_events(drive_ev, unc_dir, min_ts), [])
        unc_ev = [
            {
                "id": 1000,
                "time_created": "2026-12-31T06:00:05Z",
                "provider": "Application Error",
                "message": r"Faulting path: \\foo\Mumbo\Mumbo.Windows.exe",
                "properties": [],
            }
        ]
        self.assertEqual(len(win_gate.filter_app_events(unc_ev, unc_dir, min_ts)), 1)

    def test_run_gui_startup_probe_always_cleans_up(self) -> None:
        win_dir = r"C:\QA Builds\Mumbo Preview"
        run_tag = "abcd1234"
        expected_task = f"MumboQA-GUI-{run_tag}"

        def make_payload(**overrides):
            base = {
                "task_name": expected_task,
                "launched": True,
                "running": True,
                "pid": 3141,
                "before_pids": [99],
                "session_id": 1,
                "main_window_handle": 0,
                "cpu_delta_ms": 40.0,
                "sample_window_ms": 2000.0,
                "top_threads": [],
                "events": [],
                "launch_time_utc": "2026-12-31T06:00:00Z",
            }
            base.update(overrides)
            return "GUI_PROBE_JSON:" + json.dumps(base)

        # Case 1: PASS
        calls_pass: list[str] = []

        def runner_pass(_host, cmd, timeout=120, input_text=None):
            calls_pass.append(_decode_encoded_ps(cmd, input_text))
            if len(calls_pass) == 1:
                return subprocess.CompletedProcess([], 0, stdout=make_payload(), stderr="")
            return subprocess.CompletedProcess([], 0, stdout="GUI_CLEANUP_OK", stderr="")

        res_pass = win_gate.run_gui_startup_probe("win-host", win_dir, run_tag, ssh_runner=runner_pass)
        self.assertTrue(res_pass.passed)
        self.assertEqual(len(calls_pass), 2)
        self.assertIn(expected_task, calls_pass[1])
        self.assertIn("$targetPid = 3141", calls_pass[1])
        self.assertIn("$excludePids = @(99)", calls_pass[1])
        self.assertIn("Unregister-ScheduledTask", calls_pass[1])

        # Case 2: FAIL (CPU spin)
        calls_fail: list[str] = []

        def runner_fail(_host, cmd, timeout=120, input_text=None):
            calls_fail.append(_decode_encoded_ps(cmd, input_text))
            if len(calls_fail) == 1:
                return subprocess.CompletedProcess([], 0, stdout=make_payload(cpu_delta_ms=1980.0), stderr="")
            return subprocess.CompletedProcess([], 0, stdout="GUI_CLEANUP_OK", stderr="")

        res_fail = win_gate.run_gui_startup_probe("win-host", win_dir, run_tag, ssh_runner=runner_fail)
        self.assertFalse(res_fail.passed)
        self.assertEqual(len(calls_fail), 2)
        self.assertIn("Stop-Process", calls_fail[1])
        self.assertIn("Unregister-ScheduledTask", calls_fail[1])

        # Case 3: FAIL (missing JSON output) — must NOT sweep by path when snapshot unknown.
        calls_bad: list[str] = []

        def runner_bad(_host, cmd, timeout=120, input_text=None):
            calls_bad.append(_decode_encoded_ps(cmd, input_text))
            if len(calls_bad) == 1:
                return subprocess.CompletedProcess([], 1, stdout="", stderr="ssh failed")
            return subprocess.CompletedProcess([], 0, stdout="GUI_CLEANUP_OK", stderr="")

        res_bad = win_gate.run_gui_startup_probe("win-host", win_dir, run_tag, ssh_runner=runner_bad)
        self.assertFalse(res_bad.passed)
        self.assertEqual(len(calls_bad), 2)
        self.assertIn(expected_task, calls_bad[1])
        self.assertNotIn("Get-CimInstance Win32_Process", calls_bad[1])

        # Case 4: Malformed GUI_PROBE_JSON (JSONDecodeError) returns FAIL and skips blind path sweep.
        calls_json: list[str] = []

        def runner_json(_host, cmd, timeout=120, input_text=None):
            calls_json.append(_decode_encoded_ps(cmd, input_text))
            if len(calls_json) == 1:
                return subprocess.CompletedProcess([], 0, stdout="GUI_PROBE_JSON:{bad-json\n", stderr="")
            return subprocess.CompletedProcess([], 0, stdout="GUI_CLEANUP_OK", stderr="")

        res_json = win_gate.run_gui_startup_probe("win-host", win_dir, run_tag, ssh_runner=runner_json)
        self.assertFalse(res_json.passed)
        self.assertIn("Malformed GUI_PROBE_JSON", res_json.detail)
        self.assertEqual(len(calls_json), 2)
        self.assertNotIn("Get-CimInstance Win32_Process", calls_json[1])
        self.assertIn("Unregister-ScheduledTask", calls_json[1])

        # Case 5: TimeoutExpired returns FAIL, still unregisters task, and skips blind path sweep.
        calls_timeout: list[str] = []

        def runner_timeout(_host, cmd, timeout=120, input_text=None):
            calls_timeout.append(_decode_encoded_ps(cmd, input_text))
            if len(calls_timeout) == 1:
                raise subprocess.TimeoutExpired(cmd="ssh", timeout=timeout)
            return subprocess.CompletedProcess([], 0, stdout="GUI_CLEANUP_OK", stderr="")

        res_timeout = win_gate.run_gui_startup_probe("win-host", win_dir, run_tag, ssh_runner=runner_timeout)
        self.assertFalse(res_timeout.passed)
        self.assertIn("timed out", res_timeout.detail)
        self.assertEqual(len(calls_timeout), 2)
        self.assertIn(expected_task, calls_timeout[1])
        self.assertNotIn("Get-CimInstance Win32_Process", calls_timeout[1])
        self.assertIn("Unregister-ScheduledTask", calls_timeout[1])

        # Case 6: Unexpected exception still triggers fallback cleanup (without blind path sweep) and propagates.
        calls_exc: list[str] = []

        def runner_exc(_host, cmd, timeout=120, input_text=None):
            calls_exc.append(_decode_encoded_ps(cmd, input_text))
            if len(calls_exc) == 1:
                raise RuntimeError("ssh transport exploded")
            return subprocess.CompletedProcess([], 0, stdout="GUI_CLEANUP_OK", stderr="")

        with self.assertRaises(RuntimeError):
            win_gate.run_gui_startup_probe("win-host", win_dir, run_tag, ssh_runner=runner_exc)
        self.assertEqual(len(calls_exc), 2)
        self.assertIn(expected_task, calls_exc[1])
        self.assertNotIn("Get-CimInstance Win32_Process", calls_exc[1])
        self.assertIn("Unregister-ScheduledTask", calls_exc[1])

    def test_resolve_gui_cpu_spin_threshold_and_cli_flags(self) -> None:
        self.assertEqual(win_gate.resolve_gui_cpu_spin_threshold_ms(2.0), 1500.0)
        self.assertEqual(win_gate.resolve_gui_cpu_spin_threshold_ms(4.0), 3000.0)
        self.assertEqual(win_gate.resolve_gui_cpu_spin_threshold_ms(4.0, 1200.0), 1200.0)

        help_res = subprocess.run(
            [sys.executable, "-B", str(WIN_SCRIPT), "--help"],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertEqual(help_res.returncode, 0)
        for flag in ("--gui-settle-seconds", "--gui-sample-seconds", "--gui-cpu-spin-ms"):
            self.assertIn(flag, help_res.stdout)

        bad_res = subprocess.run(
            [
                sys.executable,
                "-B",
                str(WIN_SCRIPT),
                "--win-host",
                "win-host",
                "--win-dir",
                r"C:\QA\Mumbo",
                "--gui-sample-seconds",
                "0",
            ],
            capture_output=True,
            text=True,
            timeout=10,
            check=False,
        )
        self.assertNotEqual(bad_res.returncode, 0)


if __name__ == "__main__":
    unittest.main()
