"""Offline unit tests for the 5-gate real-user release QA scripts."""

from __future__ import annotations

import base64
import hashlib
import hmac
import importlib.util
import io
import json
import pathlib
import re
import struct
import subprocess
import sys
import tarfile
import tempfile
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


if __name__ == "__main__":
    unittest.main()
