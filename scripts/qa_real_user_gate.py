#!/usr/bin/env python3
"""
Mumbo Real-User Release Gate Harness (zero external dependencies, stdlib only).

Runs real-user, end-to-end release checks before handing builds to human testers:
  - U0-macOS:   Launch release Mumbo.app and assert no dyld / fatal / SIGTRAP crash.
  - U1-Push:    Verify real-time channel push (GET /api/v1/events SSE) delivers
                channel_created and channel_deleted within 3s without manual refresh.
  - U2-Pres:    Verify /readyz (livekit/redis/persistence) and /api/v1/presence schema.
  - SFU-Ready:  Mint HMAC-SHA256 admin JWT and call LiveKit Twirp RoomService/ListRooms.
  - M1/M2:      Audit mumbo-voice LiveKitAdapter for TrackSubscribed remote audio playback,
                and optionally inspect live published AUDIO/MICROPHONE tracks in --check-room.
  - U0-Linux:   (Optional) Inspect ELF GLIBC_x.y requirements inside --linux-tarball.

Exit code is 1 if ANY Tier A gate fails.
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import http.client
import json
import os
import pathlib
import re
import signal
import struct
import subprocess
import sys
import tarfile
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
import uuid
from dataclasses import dataclass


OPENER = urllib.request.build_opener(urllib.request.ProxyHandler({}))


@dataclass
class GateResult:
    name: str
    tier: str
    status: str  # PASS | FAIL | SKIP
    detail: str


def b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def mint_livekit_admin_jwt(api_key: str, api_secret: str, ttl_seconds: int = 300) -> str:
    now = int(time.time())
    header = {"alg": "HS256", "typ": "JWT"}
    payload = {
        "iss": api_key,
        "iat": now,
        "nbf": now - 5,
        "exp": now + ttl_seconds,
        "video": {
            "roomAdmin": True,
            "roomList": True,
        },
    }
    signing_input = (
        f"{b64url(json.dumps(header, separators=(',', ':')).encode('utf-8'))}."
        f"{b64url(json.dumps(payload, separators=(',', ':')).encode('utf-8'))}"
    )
    sig = hmac.new(api_secret.encode("utf-8"), signing_input.encode("ascii"), hashlib.sha256).digest()
    return f"{signing_input}.{b64url(sig)}"


def normalize_http_url(url: str) -> str:
    u = url.strip().rstrip("/")
    if u.startswith("ws://"):
        return "http://" + u[len("ws://"):]
    if u.startswith("wss://"):
        return "https://" + u[len("wss://"):]
    return u


def http_json(
    method: str,
    url: str,
    body: dict | None = None,
    headers: dict[str, str] | None = None,
    timeout: float = 5.0,
) -> tuple[int, dict | str]:
    req_headers = {"Accept": "application/json"}
    if headers:
        req_headers.update(headers)
    data = None
    if body is not None:
        req_headers["Content-Type"] = "application/json"
        data = json.dumps(body).encode("utf-8")
    req = urllib.request.Request(url, data=data, headers=req_headers, method=method)
    try:
        with OPENER.open(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            if not raw.strip():
                return resp.status, {}
            try:
                return resp.status, json.loads(raw)
            except json.JSONDecodeError:
                return resp.status, raw
    except urllib.error.HTTPError as err:
        raw = err.read().decode("utf-8", errors="replace")
        try:
            return err.code, json.loads(raw)
        except json.JSONDecodeError:
            return err.code, raw


class LiveKitTwirpClient:
    def __init__(self, livekit_url: str, api_key: str, api_secret: str) -> None:
        self.base_url = normalize_http_url(livekit_url)
        self.api_key = api_key
        self.api_secret = api_secret

    def _call(self, method: str, payload: dict, timeout: float = 5.0) -> tuple[int, dict | str]:
        token = mint_livekit_admin_jwt(self.api_key, self.api_secret)
        return http_json(
            "POST",
            f"{self.base_url}/twirp/livekit.RoomService/{method}",
            body=payload,
            headers={"Authorization": f"Bearer {token}"},
            timeout=timeout,
        )

    def list_rooms(self) -> tuple[int, dict | str]:
        return self._call("ListRooms", {})

    def list_participants(self, room_name: str) -> tuple[int, dict | str]:
        return self._call("ListParticipants", {"room": room_name})


def gate_livekit_sfu_ready(lk: LiveKitTwirpClient) -> GateResult:
    try:
        status, body = lk.list_rooms()
    except Exception as exc:
        return GateResult("LiveKit SFU Ready", "Tier A", "FAIL", f"Twirp ListRooms error: {exc}")
    if status != 200 or not isinstance(body, dict):
        return GateResult("LiveKit SFU Ready", "Tier A", "FAIL", f"ListRooms HTTP {status}: {str(body)[:160]}")
    rooms = body.get("rooms", [])
    if not isinstance(rooms, list):
        return GateResult("LiveKit SFU Ready", "Tier A", "FAIL", f"Invalid rooms payload: {str(body)[:160]}")
    return GateResult("LiveKit SFU Ready", "Tier A", "PASS", f"Twirp ListRooms OK ({len(rooms)} active room(s))")


def gate_macos_launch(app_path: str | None, skip_release_binaries: bool) -> GateResult:
    if skip_release_binaries or not app_path:
        return GateResult("Launch (macOS)", "Tier A", "SKIP", "skipped (--macos-app not set or --skip-release-binaries)")
    exe = pathlib.Path(app_path) / "Contents" / "MacOS" / "MumboApp"
    if not exe.exists():
        return GateResult("Launch (macOS)", "Tier A", "FAIL", f"executable missing: {exe}")

    proc = subprocess.Popen(
        [str(exe)],
        stdout=subprocess.PIPE,
        stderr=subprocess.PIPE,
        start_new_session=True,
    )
    exited_early = False
    deadline = time.monotonic() + 4.0
    while time.monotonic() < deadline:
        if proc.poll() is not None:
            exited_early = True
            break
        time.sleep(0.15)

    if exited_early:
        _, stderr_bytes = proc.communicate(timeout=2)
        stderr_text = stderr_bytes.decode("utf-8", errors="replace").strip()
        first_err = " | ".join(line.strip() for line in stderr_text.splitlines() if line.strip())[:240]
        return GateResult(
            "Launch (macOS)",
            "Tier A",
            "FAIL",
            f"exited early rc={proc.returncode}" + (f": {first_err}" if first_err else ""),
        )

    try:
        os.killpg(os.getpgid(proc.pid), signal.SIGTERM)
    except ProcessLookupError:
        pass
    try:
        _, stderr_bytes = proc.communicate(timeout=3)
    except subprocess.TimeoutExpired:
        try:
            os.killpg(os.getpgid(proc.pid), signal.SIGKILL)
        except ProcessLookupError:
            pass
        _, stderr_bytes = proc.communicate(timeout=2)

    stderr_text = stderr_bytes.decode("utf-8", errors="replace")
    for marker in ("dyld:", "Library not loaded", "Fatal error:", "SIGTRAP"):
        if marker in stderr_text:
            excerpt = next((ln.strip() for ln in stderr_text.splitlines() if marker in ln), marker)[:240]
            return GateResult("Launch (macOS)", "Tier A", "FAIL", f"fatal stderr detected: {excerpt}")

    return GateResult("Launch (macOS)", "Tier A", "PASS", "stayed alive 4.0s with no dyld/Fatal error; terminated cleanly")


def _open_sse_connection(url: str, timeout: float = 4.0) -> tuple[http.client.HTTPConnection, http.client.HTTPResponse]:
    parsed = urllib.parse.urlparse(url)
    host = parsed.hostname or "127.0.0.1"
    port = parsed.port or (443 if parsed.scheme == "https" else 80)
    path = parsed.path or "/"
    if parsed.query:
        path = f"{path}?{parsed.query}"
    cls = http.client.HTTPSConnection if parsed.scheme == "https" else http.client.HTTPConnection
    conn = cls(host, port, timeout=timeout)
    conn.request("GET", path, headers={"Accept": "text/event-stream", "Cache-Control": "no-cache"})
    resp = conn.getresponse()
    return conn, resp


def _parse_sse_block(block: str) -> tuple[str, str]:
    event_type = ""
    data_lines: list[str] = []
    for line in block.splitlines():
        if line.startswith("event:"):
            event_type = line[len("event:"):].strip()
        elif line.startswith("data:"):
            data_lines.append(line[len("data:"):].strip())
    data_text = "\n".join(data_lines)
    if not event_type and data_text:
        try:
            parsed = json.loads(data_text)
            if isinstance(parsed, dict) and isinstance(parsed.get("type"), str):
                event_type = parsed["type"]
        except json.JSONDecodeError:
            pass
    return event_type, data_text


def gate_realtime_channel_sync(server_url: str, admin_url: str, admin_token: str | None) -> GateResult:
    events_url = f"{server_url.rstrip('/')}/api/v1/events"
    channels_url = f"{admin_url.rstrip('/')}/api/v1/admin/channels"
    conn = None
    resp = None
    try:
        conn, resp = _open_sse_connection(events_url, timeout=4.0)
    except Exception as exc:
        return GateResult("Real-Time Channel Sync", "Tier A", "FAIL", f"GET /api/v1/events failed: {exc}")

    try:
        content_type = (resp.getheader("Content-Type") or "").lower()
        if resp.status != 200 or "text/event-stream" not in content_type:
            snippet = resp.read(200).decode("utf-8", errors="replace").strip()
            return GateResult(
                "Real-Time Channel Sync",
                "Tier A",
                "FAIL",
                f"GET /api/v1/events -> HTTP {resp.status} (Content-Type: {content_type or 'none'})"
                + (f": {snippet[:120]}" if snippet else ""),
            )

        collected: list[str] = []
        stop_event = threading.Event()
        connected_evt = threading.Event()
        created_evt = threading.Event()
        deleted_evt = threading.Event()
        ch_name = f"gate-sse-{uuid.uuid4().hex[:8]}"
        created_id_holder: list[str] = []

        def matches_target(event_type: str, data_text: str, raw_block: str, expected_type: str) -> bool:
            if event_type != expected_type and expected_type not in raw_block:
                return False
            if ch_name in raw_block:
                return True
            if created_id_holder and created_id_holder[0] in raw_block:
                return True
            if data_text:
                try:
                    parsed = json.loads(data_text)
                    if isinstance(parsed, dict):
                        cid = str(parsed.get("channel_id", ""))
                        ch_obj = parsed.get("channel")
                        cname = str(ch_obj.get("name", "")) if isinstance(ch_obj, dict) else ""
                        if cname == ch_name or (created_id_holder and cid == created_id_holder[0]):
                            return True
                except json.JSONDecodeError:
                    pass
            return False

        def reader() -> None:
            buf = ""
            while not stop_event.is_set():
                try:
                    line_bytes = resp.readline()
                except Exception:
                    break
                if not line_bytes:
                    break
                line = line_bytes.decode("utf-8", errors="replace")
                buf += line
                if line in ("\n", "\r\n"):
                    block = buf.strip()
                    buf = ""
                    if not block:
                        continue
                    if block.startswith(":"):
                        if "connected" in block.lower():
                            connected_evt.set()
                        continue
                    collected.append(block)
                    ev_type, data_text = _parse_sse_block(block)
                    if matches_target(ev_type, data_text, block, "channel_created"):
                        created_evt.set()
                    if matches_target(ev_type, data_text, block, "channel_deleted"):
                        deleted_evt.set()

        t = threading.Thread(target=reader, daemon=True)
        t.start()
        # Wait briefly for the server's initial `: connected` SSE comment to avoid
        # racing channel creation ahead of subscriber registration.
        connected_evt.wait(timeout=1.5)

        created_id: str | None = None
        req_headers = {"Authorization": f"Bearer {admin_token}"} if admin_token else None
        try:
            st, body = http_json(
                "POST",
                channels_url,
                body={
                    "parent_id": "root",
                    "name": ch_name,
                    "description": "temporary real-user gate SSE probe",
                    "position": 999,
                },
                headers=req_headers,
                timeout=5.0,
            )
            if st not in (200, 201) or not isinstance(body, dict) or not body.get("id"):
                return GateResult(
                    "Real-Time Channel Sync",
                    "Tier A",
                    "FAIL",
                    f"throwaway channel create failed: HTTP {st} {str(body)[:160]}",
                )
            created_id = str(body["id"])
            created_id_holder.append(created_id)
            got_create = created_evt.wait(timeout=3.0)
        finally:
            if created_id:
                del_st, _ = http_json(
                    "DELETE",
                    f"{channels_url}/{urllib.parse.quote(created_id, safe='')}",
                    headers=req_headers,
                    timeout=5.0,
                )
                if del_st not in (200, 204, 404):
                    stop_event.set()
                    return GateResult(
                        "Real-Time Channel Sync",
                        "Tier A",
                        "FAIL",
                        f"failed to delete throwaway channel {created_id}: HTTP {del_st}",
                    )

        got_delete = deleted_evt.wait(timeout=3.0)
        stop_event.set()
        if got_create and got_delete:
            return GateResult(
                "Real-Time Channel Sync",
                "Tier A",
                "PASS",
                "SSE /api/v1/events delivered channel_created and channel_deleted within 3s",
            )
        return GateResult(
            "Real-Time Channel Sync",
            "Tier A",
            "FAIL",
            f"SSE missing events (created={got_create}, deleted={got_delete}, blocks={len(collected)})",
        )
    finally:
        if conn is not None:
            try:
                conn.close()
            except Exception:
                pass


def gate_presence_and_readyz(server_url: str) -> GateResult:
    base = server_url.rstrip("/")
    try:
        rz_st, rz_body = http_json("GET", f"{base}/readyz", timeout=5.0)
    except Exception as exc:
        return GateResult("Presence Reconciliation", "Tier A", "FAIL", f"GET /readyz error: {exc}")
    if rz_st != 200 or not isinstance(rz_body, dict) or not rz_body.get("ready"):
        return GateResult("Presence Reconciliation", "Tier A", "FAIL", f"/readyz HTTP {rz_st}: {str(rz_body)[:160]}")

    comps = rz_body.get("components", {})
    comp_summary = []
    if isinstance(comps, dict):
        for key in ("livekit", "redis", "persistence"):
            c = comps.get(key)
            if isinstance(c, dict):
                comp_summary.append(f"{key}={c.get('status')}")
                if not c.get("ready"):
                    return GateResult(
                        "Presence Reconciliation",
                        "Tier A",
                        "FAIL",
                        f"/readyz component not ready: {key}={c}",
                    )

    try:
        pr_st, pr_body = http_json("GET", f"{base}/api/v1/presence", timeout=5.0)
    except Exception as exc:
        return GateResult("Presence Reconciliation", "Tier A", "FAIL", f"GET /api/v1/presence error: {exc}")
    if pr_st != 200 or not isinstance(pr_body, dict):
        return GateResult("Presence Reconciliation", "Tier A", "FAIL", f"/api/v1/presence HTTP {pr_st}: {str(pr_body)[:160]}")

    has_expected_schema = (
        isinstance(pr_body.get("channels"), list)
        or isinstance(pr_body.get("rooms"), list)
        or isinstance(pr_body.get("participants"), list)
    )
    if not has_expected_schema:
        return GateResult(
            "Presence Reconciliation",
            "Tier A",
            "FAIL",
            f"/api/v1/presence unexpected schema keys={sorted(pr_body.keys())}",
        )

    summary = ", ".join(comp_summary) if comp_summary else "ready=true"
    return GateResult(
        "Presence Reconciliation",
        "Tier A",
        "PASS",
        f"/readyz OK ({summary}); /api/v1/presence keys={sorted(pr_body.keys())}",
    )


def strip_rust_comments(source: str) -> str:
    no_block = re.sub(r"/\*.*?\*/", "", source, flags=re.DOTALL)
    return "\n".join(line.split("//", 1)[0] for line in no_block.splitlines())


def audit_livekit_adapter_source(source: str) -> tuple[bool, list[str]]:
    code = strip_rust_comments(source)
    has_subscribed = "TrackSubscribed" in code
    has_unsubscribed = "TrackUnsubscribed" in code
    playback_markers = (
        "NativeAudioStream",
        "cpal",
        "rodio",
        "AudioOutput",
        "play_remote",
        "output_stream",
        "start_playback",
        "audio_sink",
        "AudioSink",
    )
    matched_playback = [m for m in playback_markers if m in code]
    ok = True
    findings: list[str] = []
    if not has_subscribed:
        ok = False
        findings.append("missing RoomEvent::TrackSubscribed handler")
    if not has_unsubscribed:
        ok = False
        findings.append("missing RoomEvent::TrackUnsubscribed handler")
    if not matched_playback:
        ok = False
        findings.append("no remote audio playback sink found in livekit_adapter.rs")
    if ok:
        findings.append(f"TrackSubscribed/Unsubscribed + playback({','.join(matched_playback)}) present")
    return ok, findings


def gate_remote_audio_playback(
    repo_root: pathlib.Path | None,
    lk: LiveKitTwirpClient,
    check_room: str | None,
) -> GateResult:
    findings: list[str] = []
    ok = True

    if repo_root is not None:
        adapter_path = repo_root / "core" / "crates" / "mumbo-voice" / "src" / "livekit_adapter.rs"
        if not adapter_path.exists():
            return GateResult("Remote Audio Playback", "Tier A", "FAIL", f"missing source file: {adapter_path}")
        src_ok, src_findings = audit_livekit_adapter_source(adapter_path.read_text(encoding="utf-8", errors="replace"))
        ok = ok and src_ok
        findings.extend(src_findings)
    else:
        findings.append("source audit skipped (--repo-root absent)")

    if check_room:
        try:
            st, body = lk.list_participants(check_room)
        except Exception as exc:
            return GateResult("Remote Audio Playback", "Tier A", "FAIL", f"ListParticipants({check_room}) error: {exc}")
        if st != 200 or not isinstance(body, dict):
            return GateResult(
                "Remote Audio Playback",
                "Tier A",
                "FAIL",
                f"ListParticipants({check_room}) HTTP {st}: {str(body)[:160]}",
            )
        parts = body.get("participants", [])
        active_mic_users = []
        for p in parts:
            p_state = str(p.get("state", ""))
            tracks = p.get("tracks", []) or []
            mic_tracks = [
                t for t in tracks
                if str(t.get("type", "")).upper() == "AUDIO"
                and str(t.get("source", "")).upper() == "MICROPHONE"
            ]
            if p_state.upper() == "ACTIVE" and mic_tracks:
                muted_flags = [bool(t.get("muted", False)) for t in mic_tracks]
                active_mic_users.append(f"{p.get('identity', '?')}(muted={muted_flags})")
        if not active_mic_users:
            ok = False
            findings.append(
                f"room={check_room}: {len(parts)} participant(s), 0 ACTIVE with published AUDIO/MICROPHONE track"
            )
        else:
            findings.append(f"room={check_room}: ACTIVE mic tracks from {', '.join(active_mic_users)}")

    return GateResult(
        "Remote Audio Playback",
        "Tier A",
        "PASS" if ok else "FAIL",
        "; ".join(findings),
    )


def _glibc_tuple(ver: str) -> tuple[int, ...]:
    nums = [int(n) for n in ver.removeprefix("GLIBC_").split(".")]
    while len(nums) > 2 and nums[-1] == 0:
        nums.pop()
    return tuple(nums)


_SHARED_LIB_MAX_GLIBC = (2, 35)
_GUI_WEAK_MAX_GLIBC = (2, 39)
_STB_WEAK = 2
_VER_FLG_WEAK = 0x2


def evaluate_glibc_version(
    max_ver: str | None,
    max_file: str | None,
    *,
    weak_max_ver: str | None = None,
    weak_max_file: str | None = None,
    max_weak_allowed: tuple[int, ...] = _GUI_WEAK_MAX_GLIBC,
) -> GateResult:
    if max_ver is None and weak_max_ver is None:
        return GateResult("Linux Runtime Compat", "Tier B", "SKIP", "no GLIBC symbols detected")
    if max_ver is not None and _glibc_tuple(max_ver) > (2, 39):
        return GateResult(
            "Linux Runtime Compat",
            "Tier B",
            "FAIL",
            f"{max_file} requires {max_ver} (> Ubuntu 24.04 glibc 2.39 and Ubuntu 22.04 glibc 2.35)",
        )
    if max_ver is not None and _glibc_tuple(max_ver) > _SHARED_LIB_MAX_GLIBC:
        return GateResult(
            "Linux Runtime Compat",
            "Tier B",
            "FAIL",
            f"{max_file} requires {max_ver} (> Ubuntu 22.04 glibc 2.35)",
        )
    if weak_max_ver is not None and _glibc_tuple(weak_max_ver) > max_weak_allowed:
        cap = ".".join(str(p) for p in max_weak_allowed)
        return GateResult(
            "Linux Runtime Compat",
            "Tier B",
            "FAIL",
            f"{weak_max_file} has weak ref {weak_max_ver} (> allowed weak glibc {cap})",
        )
    detail = f"max required glibc is {max_ver} ({max_file})"
    if weak_max_ver is not None and _glibc_tuple(weak_max_ver) > _SHARED_LIB_MAX_GLIBC:
        detail += f"; weak optional ref {weak_max_ver} ({weak_max_file})"
    return GateResult("Linux Runtime Compat", "Tier B", "PASS", detail)


def _cstr(buf: bytes, off: int) -> str | None:
    if off < 0 or off >= len(buf):
        return None
    end = buf.find(b"\x00", off)
    if end == -1:
        return None
    return buf[off:end].decode("utf-8", errors="replace")


_GLIBC_VERSION_RE = re.compile(r"^GLIBC_[0-9]+(?:\.[0-9]+)*$")


def extract_glibc_symbol_versions_from_elf_bytes(data: bytes) -> tuple[list[str], list[str]] | None:
    """Parse ELF64 little-endian .gnu.version_r + .dynsym/.gnu.version into (required, weak).

    Returns None on malformed, truncated, or incomplete ELF64 tables so callers
    can fail closed rather than misclassifying a required symbol as weak.
    """
    if len(data) < 64 or data[:4] != b"\x7fELF" or data[4] != 2 or data[5] != 1:
        return None
    e_shoff = struct.unpack_from("<Q", data, 40)[0]
    e_shentsize, e_shnum, e_shstrndx = struct.unpack_from("<HHH", data, 58)
    if e_shoff == 0 or e_shnum == 0 or e_shentsize < 64 or e_shstrndx >= e_shnum:
        return None
    if e_shoff + e_shnum * e_shentsize > len(data):
        return None

    def shdr(i: int) -> tuple[int, ...]:
        return struct.unpack_from("<IIQQQQIIQQ", data, e_shoff + i * e_shentsize)

    def sec_slice(s: tuple[int, ...]) -> bytes | None:
        sh_offset, sh_size = s[4], s[5]
        if sh_offset + sh_size > len(data):
            return None
        return data[sh_offset:sh_offset + sh_size]

    shstr_data = sec_slice(shdr(e_shstrndx))
    if shstr_data is None:
        return None

    secs: dict[str, tuple[int, ...]] = {}
    for i in range(e_shnum):
        s = shdr(i)
        name = _cstr(shstr_data, s[0])
        if name is None:
            return None
        secs[name] = s

    if ".dynstr" not in secs or ".gnu.version_r" not in secs:
        return None
    if ".dynsym" not in secs or ".gnu.version" not in secs:
        return None

    dynstr = sec_slice(secs[".dynstr"])
    verneed_data = sec_slice(secs[".gnu.version_r"])
    dynsym_s = secs[".dynsym"]
    dynsym_data = sec_slice(dynsym_s)
    ver_data = sec_slice(secs[".gnu.version"])
    if dynstr is None or verneed_data is None or dynsym_data is None or ver_data is None:
        return None

    ver_info: dict[int, tuple[str, int]] = {}
    required: set[str] = set()
    weak: set[str] = set()
    pos = 0
    verneed_len = len(verneed_data)
    for _ in range(secs[".gnu.version_r"][7]):
        if pos + 16 > verneed_len:
            return None
        _, vn_cnt, _, vn_aux, vn_next = struct.unpack_from("<HHIII", verneed_data, pos)
        apos = pos + vn_aux
        for _ in range(vn_cnt):
            if apos + 16 > verneed_len:
                return None
            _, vna_flags, vna_other, vna_name, vna_next = struct.unpack_from("<IHHII", verneed_data, apos)
            vname = _cstr(dynstr, vna_name)
            if vname is None:
                return None
            if _GLIBC_VERSION_RE.match(vname):
                ver_info[vna_other] = (vname, vna_flags)
                if vna_flags & _VER_FLG_WEAK:
                    weak.add(vname)
                else:
                    required.add(vname)
            if vna_next == 0:
                break
            if apos + vna_next > verneed_len:
                return None
            apos += vna_next
        if vn_next == 0:
            break
        if pos + vn_next > verneed_len:
            return None
        pos += vn_next

    entsize = dynsym_s[9]
    if entsize < 24 or len(dynsym_data) % entsize != 0 or len(ver_data) % 2 != 0:
        return None
    n_syms = len(dynsym_data) // entsize
    if n_syms != len(ver_data) // 2:
        return None
    for i in range(n_syms):
        _, st_info, _, st_shndx, _, _ = struct.unpack_from("<IBBHQQ", dynsym_data, i * entsize)
        vidx = struct.unpack_from("<H", ver_data, i * 2)[0] & 0x7FFF
        if st_shndx == 0 and vidx in ver_info:
            vname, _ = ver_info[vidx]
            if (st_info >> 4) != _STB_WEAK:
                required.add(vname)

    # Any version referenced by at least one non-weak Vernaux or symbol is required.
    weak -= required
    return sorted(required, key=_glibc_tuple), sorted(weak, key=_glibc_tuple)


def parse_objdump_glibc_versions(stdout: str) -> tuple[list[str], list[str]]:
    """Split objdump -T output into (required, weak) GLIBC versions."""
    required: set[str] = set()
    weak: set[str] = set()
    line_re = re.compile(r"^[0-9a-fA-F]+\s(.{7})\s+.*?\((GLIBC_\d+\.\d+(?:\.\d+)?)\)\s+\S+")
    for line in stdout.splitlines():
        m = line_re.match(line)
        if not m:
            continue
        flags, ver = m.group(1), m.group(2)
        if "w" in flags:
            weak.add(ver)
        else:
            required.add(ver)
    # Any version referenced by at least one non-weak symbol is required.
    weak -= required
    return sorted(required, key=_glibc_tuple), sorted(weak, key=_glibc_tuple)


def parse_readelf_glibc_versions(stdout: str) -> tuple[list[str], list[str]]:
    """Split readelf -V output into (required, weak) GLIBC versions."""
    required: set[str] = set()
    weak: set[str] = set()
    ver_re = re.compile(r"Name:\s+(GLIBC_\d+\.\d+(?:\.\d+)?)\s+Flags:\s+(\S+)")
    for m in ver_re.finditer(stdout):
        ver, flags = m.group(1), m.group(2)
        if "WEAK" in flags:
            weak.add(ver)
        else:
            required.add(ver)
    weak -= required
    return sorted(required, key=_glibc_tuple), sorted(weak, key=_glibc_tuple)


def extract_glibc_symbol_versions(path: pathlib.Path) -> tuple[list[str], list[str]]:
    """Return (required_versions, weak_versions) for an ELF binary.

    When the primary ELF64 parser cannot verify both VER_FLG_WEAK and STB_WEAK,
    fallbacks fail closed by classifying all discovered versions as required.
    """
    parsed = extract_glibc_symbol_versions_from_elf_bytes(path.read_bytes())
    if parsed is not None:
        return parsed
    for cmd, parser in (
        (["readelf", "-V", str(path)], parse_readelf_glibc_versions),
        (["objdump", "-T", str(path)], parse_objdump_glibc_versions),
    ):
        try:
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=10, check=False)
        except FileNotFoundError:
            continue
        if res.returncode == 0 and res.stdout:
            req, weak = parser(res.stdout)
            combined = sorted(set(req) | set(weak), key=_glibc_tuple)
            if combined:
                return combined, []
    return extract_glibc_versions_pure_python(path), []


def extract_glibc_versions_with_tools(path: pathlib.Path) -> list[str] | None:
    """Return all GLIBC versions discovered via readelf/objdump conservatively."""
    for cmd, parser in (
        (["readelf", "-V", str(path)], parse_readelf_glibc_versions),
        (["objdump", "-T", str(path)], parse_objdump_glibc_versions),
    ):
        try:
            res = subprocess.run(cmd, capture_output=True, text=True, timeout=10, check=False)
        except FileNotFoundError:
            continue
        if res.returncode == 0 and res.stdout:
            req, weak = parser(res.stdout)
            return sorted(set(req) | set(weak), key=_glibc_tuple)
    return None


def extract_glibc_versions_pure_python(path: pathlib.Path) -> list[str]:
    data = path.read_bytes()
    if data[:4] != b"\x7fELF":
        return []
    matches = set(m.decode("ascii") for m in re.findall(rb"GLIBC_[0-9]+\.[0-9]+(?:\.[0-9]+)?", data))
    return sorted(matches, key=_glibc_tuple)


def gate_linux_runtime_compat(tarball_path: str | None, skip_release_binaries: bool) -> GateResult:
    if skip_release_binaries or not tarball_path:
        return GateResult("Linux Runtime Compat", "Tier B", "SKIP", "skipped (--linux-tarball not set or --skip-release-binaries)")
    tb = pathlib.Path(tarball_path)
    if not tb.exists():
        return GateResult("Linux Runtime Compat", "Tier B", "FAIL", f"tarball missing: {tb}")

    max_req_ver = None
    max_req_file = None
    max_weak_ver = None
    max_weak_file = None
    with tempfile.TemporaryDirectory(prefix="mumbo-gate-linux-") as tmpdir:
        with tarfile.open(tb, "r:*") as tf:
            targets = [
                m for m in tf.getmembers()
                if m.isfile() and os.path.basename(m.name) in ("libmumbo_voice.so", "libmumbo_core.so", "mumbo-linux")
            ]
            if not targets:
                return GateResult("Linux Runtime Compat", "Tier B", "FAIL", "no Linux binary or .so found in tarball")
            for m in targets:
                fname = os.path.basename(m.name)
                out_path = pathlib.Path(tmpdir) / fname
                src = tf.extractfile(m)
                if src is None:
                    continue
                out_path.write_bytes(src.read())
                req_vers, weak_vers = extract_glibc_symbol_versions(out_path)
                file_req_max = req_vers[-1] if req_vers else None
                file_weak_max = weak_vers[-1] if weak_vers else None
                # Shared libraries must remain strictly <= GLIBC_2.35 (even weak refs).
                weak_cap = _GUI_WEAK_MAX_GLIBC if fname == "mumbo-linux" else _SHARED_LIB_MAX_GLIBC
                per_file = evaluate_glibc_version(
                    file_req_max,
                    fname,
                    weak_max_ver=file_weak_max,
                    weak_max_file=fname,
                    max_weak_allowed=weak_cap,
                )
                if per_file.status == "FAIL":
                    return per_file
                if file_req_max and (max_req_ver is None or _glibc_tuple(file_req_max) > _glibc_tuple(max_req_ver)):
                    max_req_ver = file_req_max
                    max_req_file = fname
                if file_weak_max and (max_weak_ver is None or _glibc_tuple(file_weak_max) > _glibc_tuple(max_weak_ver)):
                    max_weak_ver = file_weak_max
                    max_weak_file = fname

    return evaluate_glibc_version(
        max_req_ver,
        max_req_file,
        weak_max_ver=max_weak_ver,
        weak_max_file=max_weak_file,
    )


def compute_verdict(results: list[GateResult]) -> tuple[bool, str]:
    tier_a_failed = any(r.tier == "Tier A" and r.status == "FAIL" for r in results)
    if tier_a_failed:
        return False, "VERDICT: BLOCKED (DO NOT HAND TO HUMANS)"
    return True, "VERDICT: PASS (READY FOR HUMAN TESTING)"


def print_scorecard(results: list[GateResult]) -> bool:
    icon = {"PASS": "✅ PASS", "FAIL": "❌ FAIL", "SKIP": "⏭️ SKIP"}
    print("\n=== Mumbo Real-User Release Gate Scorecard ===")
    print(f"{'Gate':<26} {'Tier':<7} {'Status':<10} Detail")
    print("-" * 100)
    for r in results:
        print(f"{r.name:<26} {r.tier:<7} {icon[r.status]:<10} {r.detail}")
    print("-" * 100)
    ok, verdict = compute_verdict(results)
    print(verdict)
    return ok


def detect_repo_root(explicit: str | None) -> pathlib.Path | None:
    if explicit:
        p = pathlib.Path(explicit)
        return p if p.exists() else None
    cwd = pathlib.Path.cwd()
    if (cwd / "core" / "crates" / "mumbo-voice" / "src" / "livekit_adapter.rs").exists():
        return cwd
    script_parent = pathlib.Path(__file__).resolve().parent.parent
    if (script_parent / "core" / "crates" / "mumbo-voice" / "src" / "livekit_adapter.rs").exists():
        return script_parent
    return None


def main() -> int:
    parser = argparse.ArgumentParser(description="Mumbo Real-User Release Gate Harness")
    parser.add_argument("--server-url", default="http://127.0.0.1:8080", help="Mumbo server base HTTP URL")
    parser.add_argument("--livekit-url", default="http://127.0.0.1:7880", help="LiveKit HTTP/WS base URL")
    parser.add_argument("--livekit-key", default="devkey", help="LiveKit API key for Twirp admin checks")
    parser.add_argument("--livekit-secret", default="secret", help="LiveKit API secret for Twirp admin checks")
    parser.add_argument("--macos-app", default=None, help="Path to packaged Mumbo.app for launch gate")
    parser.add_argument("--linux-tarball", default=None, help="Path to mumbo-linux-x64.tar.gz for GLIBC check")
    parser.add_argument(
        "--admin-url",
        default="http://127.0.0.1:8090",
        help="Admin API base URL (MUMBO_ADMIN_LISTEN_ADDR)",
    )
    parser.add_argument(
        "--admin-token",
        default=os.environ.get("MUMBO_ADMIN_BOOTSTRAP_TOKEN"),
        help="Admin bearer token used to create and delete the throwaway channel",
    )
    parser.add_argument("--mcp-token", default=None, help="Optional MCP Bearer token")
    parser.add_argument("--repo-root", default=None, help="Path to mumbo repo root for media pipeline audit")
    parser.add_argument("--check-room", default=None, help="Optional LiveKit room name to verify ACTIVE mic tracks")
    parser.add_argument("--skip-release-binaries", action="store_true", help="Skip macOS/Linux release artifact checks")
    args = parser.parse_args()

    lk = LiveKitTwirpClient(args.livekit_url, args.livekit_key, args.livekit_secret)
    repo_root = detect_repo_root(args.repo_root)

    results = [
        gate_macos_launch(args.macos_app, args.skip_release_binaries),
        gate_realtime_channel_sync(args.server_url, args.admin_url, args.admin_token),
        gate_presence_and_readyz(args.server_url),
        gate_remote_audio_playback(repo_root, lk, args.check_room),
        gate_livekit_sfu_ready(lk),
        gate_linux_runtime_compat(args.linux_tarball, args.skip_release_binaries),
    ]

    ok = print_scorecard(results)
    return 0 if ok else 1


if __name__ == "__main__":
    sys.exit(main())
