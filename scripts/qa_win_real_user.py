#!/usr/bin/env python3
"""Reusable Windows Real-User 2-Client Release Gate Probe.

Builds and executes a temporary .NET 8 probe on a remote Windows host directly
against the *shipped* preview binaries (Mumbo.Core.dll, mumbo_core.dll,
mumbo_voice.dll) using two real MumboSessionStore + NativeVoiceTransport
instances. Simultaneously queries LiveKit Twirp RoomService to verify real
SFU participant presence and published microphone audio tracks.

All hostnames, URLs, credentials, and paths are parameterized via CLI flags.
Zero third-party dependencies (Python 3 stdlib only).
"""

from __future__ import annotations

import argparse
import base64
import hashlib
import hmac
import json
import math
import os
import re
import secrets
import shlex
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import urllib.error
import urllib.parse
import urllib.request
from dataclasses import dataclass
from datetime import datetime, timezone
from typing import Any, Callable


GUI_TARGET_EXE = "Mumbo.Windows.exe"
RELEVANT_EVENT_IDS = (1000, 1002, 1026)
DEFAULT_GUI_SETTLE_SECONDS = 8.0
DEFAULT_GUI_SAMPLE_SECONDS = 2.0
DEFAULT_GUI_CPU_SPIN_THRESHOLD_MS = 1500.0
DEFAULT_GUI_CPU_SPIN_RATIO = 0.75
_EVENT_PATH_HEADER_RE = re.compile(r"(?:faulting\s+)?application\s+path:\s*([^\r\n]+)", re.IGNORECASE)
_ISO_FRAC_RE = re.compile(r"(\.\d{6})\d+")
_PS_SINGLE_QUOTES_RE = re.compile(r"['\u2018\u2019\u201a\u201b]")


@dataclass
class CheckResult:
    code: str
    name: str
    passed: bool
    detail: str
    issue_hint: str = ""


def _b64url(data: bytes) -> str:
    return base64.urlsafe_b64encode(data).rstrip(b"=").decode("ascii")


def mint_livekit_admin_jwt(
    api_key: str,
    api_secret: str,
    room: str | None = None,
    ttl_seconds: int = 120,
) -> str:
    """Mint a LiveKit admin JWT (roomList + roomAdmin, optionally room-scoped) via HMAC-SHA256."""
    now = int(time.time())
    header = {"alg": "HS256", "typ": "JWT"}
    video_grant: dict[str, Any] = {
        "roomList": True,
        "roomAdmin": True,
    }
    if room:
        video_grant["room"] = room
    payload = {
        "iss": api_key,
        "sub": "qa-win-real-user-probe",
        "iat": now,
        "nbf": now - 5,
        "exp": now + ttl_seconds,
        "video": video_grant,
    }
    signing_input = (
        f"{_b64url(json.dumps(header, separators=(',', ':')).encode('utf-8'))}."
        f"{_b64url(json.dumps(payload, separators=(',', ':')).encode('utf-8'))}"
    ).encode("ascii")
    sig = hmac.new(api_secret.encode("utf-8"), signing_input, hashlib.sha256).digest()
    return f"{signing_input.decode('ascii')}.{_b64url(sig)}"


def normalize_http_url(url: str) -> str:
    trimmed = url.strip().rstrip("/")
    if trimmed.startswith("ws://"):
        return "http://" + trimmed[len("ws://") :]
    if trimmed.startswith("wss://"):
        return "https://" + trimmed[len("wss://") :]
    return trimmed


def twirp_post(
    livekit_http_url: str,
    method: str,
    payload: dict[str, Any],
    api_key: str,
    api_secret: str,
    timeout: float = 10.0,
) -> dict[str, Any]:
    token = mint_livekit_admin_jwt(api_key, api_secret, room=payload.get("room"))
    url = f"{normalize_http_url(livekit_http_url)}/twirp/livekit.RoomService/{method}"
    req = urllib.request.Request(
        url,
        data=json.dumps(payload).encode("utf-8"),
        headers={
            "Authorization": f"Bearer {token}",
            "Content-Type": "application/json",
        },
        method="POST",
    )
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    with opener.open(req, timeout=timeout) as resp:
        raw = resp.read().decode("utf-8", errors="replace")
        return json.loads(raw) if raw.strip() else {}


def rest_json(
    method: str,
    url: str,
    body: dict[str, Any] | None = None,
    timeout: float = 10.0,
    bearer_token: str | None = None,
) -> tuple[int, dict[str, Any] | None]:
    data = json.dumps(body).encode("utf-8") if body is not None else None
    headers = {"Content-Type": "application/json"} if body is not None else {}
    if bearer_token:
        headers["Authorization"] = f"Bearer {bearer_token}"
    req = urllib.request.Request(url, data=data, headers=headers, method=method)
    opener = urllib.request.build_opener(urllib.request.ProxyHandler({}))
    try:
        with opener.open(req, timeout=timeout) as resp:
            raw = resp.read().decode("utf-8", errors="replace")
            return resp.status, (json.loads(raw) if raw.strip() else None)
    except urllib.error.HTTPError as exc:
        raw = exc.read().decode("utf-8", errors="replace")
        try:
            parsed = json.loads(raw) if raw.strip() else None
        except json.JSONDecodeError:
            parsed = {"raw": raw}
        return exc.code, parsed


def render_csproj(win_dir: str) -> str:
    safe_dir = win_dir.rstrip("\\/")
    return f"""<Project Sdk="Microsoft.NET.Sdk">
  <PropertyGroup>
    <OutputType>Exe</OutputType>
    <TargetFramework>net8.0</TargetFramework>
    <ImplicitUsings>enable</ImplicitUsings>
    <Nullable>enable</Nullable>
    <AllowUnsafeBlocks>true</AllowUnsafeBlocks>
    <PlatformTarget>x64</PlatformTarget>
  </PropertyGroup>
  <ItemGroup>
    <Reference Include="Mumbo.Core">
      <HintPath>{safe_dir}\\Mumbo.Core.dll</HintPath>
      <Private>true</Private>
    </Reference>
  </ItemGroup>
  <ItemGroup>
    <Content Include="{safe_dir}\\mumbo_core.dll" Link="mumbo_core.dll">
      <CopyToOutputDirectory>PreserveNewest</CopyToOutputDirectory>
    </Content>
    <Content Include="{safe_dir}\\mumbo_voice.dll" Link="mumbo_voice.dll">
      <CopyToOutputDirectory>PreserveNewest</CopyToOutputDirectory>
    </Content>
  </ItemGroup>
</Project>
"""


CSHARP_PROGRAM = r"""
using System.Text.Json;
using Mumbo.Core.Interop;
using Mumbo.Core.Models;
using Mumbo.Core.Services;

static HttpClient MakeHttp() => new(new HttpClientHandler { UseProxy = false })
{
    Timeout = TimeSpan.FromSeconds(15),
};

string serverUrl = args[0];
string runTag = args[1];
bool externalChannelSync = args.Length >= 3 && string.Equals(args[2], "external-channel-sync", StringComparison.OrdinalIgnoreCase);
string idA = $"qa-win-a-{runTag}";
string idB = $"qa-win-b-{runTag}";
string syncChannelName = $"qa-sync-{runTag}";

var results = new Dictionary<string, object?>();
string? createdChannelId = null;

using var httpA = MakeHttp();
using var httpB = MakeHttp();

NativeVoiceTransport? voiceA = null;
NativeVoiceTransport? voiceB = null;
MumboSessionStore? sessionA = null;
MumboSessionStore? sessionB = null;

try
{
    // --- W-U0: native backend health ---
    string coreVer = MumboCoreNative.GetVersion();
    string voiceVer = MumboVoiceNative.GetVersion();
    voiceA = NativeVoiceTransport.CreateDefault();
    voiceB = NativeVoiceTransport.CreateDefault();

    bool u0Ok = voiceA.IsUsingNativeBackend && voiceB.IsUsingNativeBackend;
    results["W-U0"] = new
    {
        passed = u0Ok,
        core_version = coreVer,
        voice_version = voiceVer,
        backend_a = voiceA.BackendName,
        backend_b = voiceB.BackendName,
        native_a = voiceA.IsUsingNativeBackend,
        native_b = voiceB.IsUsingNativeBackend,
    };

    sessionA = new MumboSessionStore(voiceA, clientFactory: u => new MumboApiClient(u, httpA));
    sessionB = new MumboSessionStore(voiceB, clientFactory: u => new MumboApiClient(u, httpB));

    var bookmarkA = new ServerBookmark("qa-a", "QA-A", serverUrl, idA, $"QA Win A ({runTag})");
    var bookmarkB = new ServerBookmark("qa-b", "QA-B", serverUrl, idB, $"QA Win B ({runTag})");
    await sessionA.ConnectAsync(bookmarkA);
    await sessionB.ConnectAsync(bookmarkB);

    string rootId = sessionA.ServerInfo?.RootChannelId ?? "root";
    Channel? targetChannel = sessionA.Channels.FirstOrDefault(c =>
        c.Id != rootId && c.Name.Contains("Voice", StringComparison.OrdinalIgnoreCase))
        ?? sessionA.Channels.FirstOrDefault(c => c.Id != rootId)
        ?? sessionA.Channels.FirstOrDefault();

    string targetChannelId = targetChannel?.Id ?? rootId;
    string targetRoomName = targetChannel?.RoomName ?? $"mumbo-{targetChannelId}";

    // --- W-U1: Real-time channel sync (NO manual RefreshChannelsAsync on Client B) ---
    bool stdinTimedOut = false;
    try
    {
        string? syncCreateError = null;
        if (externalChannelSync)
        {
            string syncReqPayload = JsonSerializer.Serialize(new
            {
                root_id = rootId,
                channel_name = syncChannelName,
            });
            Console.WriteLine("READY_FOR_CHANNEL_SYNC:" + syncReqPayload);
            Console.Out.Flush();

            var syncReadTask = Task.Run(() => Console.In.ReadLine());
            var completed = await Task.WhenAny(syncReadTask, Task.Delay(20000));
            if (completed != syncReadTask)
            {
                stdinTimedOut = true;
                syncCreateError = "Timed out waiting for admin-authenticated probe channel creation";
            }
            else
            {
                string? line = await syncReadTask;
                if (line is not null && line.StartsWith("CHANNEL_CREATED:", StringComparison.Ordinal))
                {
                    createdChannelId = line.Substring("CHANNEL_CREATED:".Length).Trim();
                    if (string.IsNullOrEmpty(createdChannelId))
                    {
                        createdChannelId = null;
                        syncCreateError = "Admin channel creation returned empty channel id";
                    }
                }
                else if (line is not null && line.StartsWith("CHANNEL_CREATE_FAILED:", StringComparison.Ordinal))
                {
                    syncCreateError = line.Substring("CHANNEL_CREATE_FAILED:".Length).Trim();
                }
                else
                {
                    syncCreateError = "Unexpected or empty response while waiting for admin probe channel creation";
                }
            }
        }
        else
        {
            Channel created = await sessionA.CreateChannelAsync(new CreateChannelRequest(
                ParentId: rootId,
                Name: syncChannelName,
                Description: "Temporary QA sync probe"));
            createdChannelId = created.Id;
        }

        if (createdChannelId is null)
        {
            results["W-U1"] = new
            {
                passed = false,
                detail = string.IsNullOrWhiteSpace(syncCreateError)
                    ? "Probe channel creation failed"
                    : syncCreateError,
            };
        }
        else
        {
            bool seenByB = false;
            var deadline = DateTime.UtcNow.AddSeconds(3);
            while (DateTime.UtcNow < deadline)
            {
                if (sessionB.Channels.Any(c => c.Id == createdChannelId))
                {
                    seenByB = true;
                    break;
                }
                await Task.Delay(200);
            }

            results["W-U1"] = new
            {
                passed = seenByB,
                created_channel_id = createdChannelId,
                count_a = sessionA.Channels.Count,
                count_b = sessionB.Channels.Count,
                detail = seenByB
                    ? $"Client B auto-synced channel {createdChannelId} within 3s"
                    : $"Client B did NOT see {createdChannelId} after 3s without manual refresh (A={sessionA.Channels.Count}, B={sessionB.Channels.Count})",
            };
        }
    }
    catch (Exception ex)
    {
        results["W-U1"] = new { passed = false, detail = ex.Message };
    }
    finally
    {
        if (externalChannelSync)
        {
            Console.WriteLine("CHANNEL_SYNC_DONE");
            Console.Out.Flush();
            createdChannelId = null;
        }
        else if (createdChannelId is not null)
        {
            try { await sessionA.DeleteChannelAsync(createdChannelId); } catch { }
            createdChannelId = null;
        }
    }

    // --- W-U2: Direct channel switch (JoinChannelAsync root -> target WITHOUT LeaveChannelAsync) ---
    if (targetChannelId == rootId)
    {
        results["W-U2"] = new { passed = false, detail = "No second channel available on server to test switching" };
    }
    else
    {
        try
        {
            await sessionA.JoinChannelAsync(rootId);
            await Task.Delay(600);
            await sessionA.JoinChannelAsync(targetChannelId);
            results["W-U2"] = new
            {
                passed = sessionA.ActiveChannelId == targetChannelId,
                active_channel = sessionA.ActiveChannelId,
                detail = $"Switched directly from {rootId} to {targetChannelId} without LeaveChannelAsync()",
            };
        }
        catch (Exception ex)
        {
            string nativeState = voiceA.GetNativeStateJson() ?? string.Empty;
            results["W-U2"] = new
            {
                passed = false,
                error = ex.GetType().Name + ": " + ex.Message,
                native_state = nativeState,
                detail = $"Direct switch {rootId} -> {targetChannelId} threw: {ex.Message}",
            };
        }
    }

    // Reset both sessions cleanly before W-U3 & W-M1 so both test the real 2-user state
    try { await sessionA.LeaveChannelAsync(); } catch { }
    try { await sessionB.LeaveChannelAsync(); } catch { }
    await Task.Delay(500);

    // Ensure default VoiceActivity mode and unmuted/undeafened
    sessionA.TransmitMode = TransmitMode.VoiceActivity;
    sessionB.TransmitMode = TransmitMode.VoiceActivity;

    await sessionA.JoinChannelAsync(targetChannelId);
    await sessionB.JoinChannelAsync(targetChannelId);

    // Wait 3s for SFU connection & any participant sync
    await Task.Delay(3000);

    // Signal Python host to query LiveKit Twirp ListParticipants while BOTH clients are live
    string readyPayload = JsonSerializer.Serialize(new
    {
        room = targetRoomName,
        channel_id = targetChannelId,
        client_a = idA,
        client_b = idB,
        transmitting_a = sessionA.IsTransmitting,
        transmitting_b = sessionB.IsTransmitting,
        muted_a = sessionA.IsMuted,
        muted_b = sessionB.IsMuted,
    });
    Console.WriteLine("READY_FOR_SFU:" + readyPayload);
    Console.Out.Flush();

    // Wait for Python side to finish LiveKit Twirp inspection (max 20s)
    if (!stdinTimedOut)
    {
        var readTask = Task.Run(() => Console.In.ReadLine());
        await Task.WhenAny(readTask, Task.Delay(20000));
    }

    // --- W-U3: Real 2-user mutual visibility ---
    var aIds = sessionA.Participants.Select(p => p.Identity).ToArray();
    var bIds = sessionB.Participants.Select(p => p.Identity).ToArray();
    bool aSeesB = aIds.Contains(idB);
    bool bSeesA = bIds.Contains(idA);
    bool u3Ok = aIds.Length >= 2 && bIds.Length >= 2 && aSeesB && bSeesA;

    results["W-U3"] = new
    {
        passed = u3Ok,
        channel_id = targetChannelId,
        room = targetRoomName,
        client_a_participants = aIds,
        client_b_participants = bIds,
        native_state_a = voiceA.GetNativeStateJson(),
        native_state_b = voiceB.GetNativeStateJson(),
        detail = u3Ok
            ? $"Both clients see each other (A={aIds.Length}, B={bIds.Length})"
            : $"Mutual visibility failed: A sees [{string.Join(", ", aIds)}], B sees [{string.Join(", ", bIds)}]",
    };

    try { await sessionA.LeaveChannelAsync(); } catch { }
    try { await sessionB.LeaveChannelAsync(); } catch { }
    try { await sessionA.DisconnectAsync(); } catch { }
    try { await sessionB.DisconnectAsync(); } catch { }
}
catch (Exception ex)
{
    results["FATAL"] = ex.ToString();
}
finally
{
    sessionA?.Dispose();
    sessionB?.Dispose();
    voiceA?.Dispose();
    voiceB?.Dispose();
}

Console.WriteLine("RESULT_JSON:" + JsonSerializer.Serialize(results));
Console.Out.Flush();
"""


def run_ssh(
    win_host: str,
    cmd: str,
    timeout: int = 120,
    input_text: str | None = None,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", win_host, cmd],
        input=input_text,
        capture_output=True,
        text=True,
        encoding="utf-8",
        errors="replace",
        timeout=timeout,
    )


def redact_secret(text: str, secret: str | None) -> str:
    if not secret:
        return text
    return text.replace(secret, "[REDACTED]")


def should_use_admin_channel_probe(admin_url: str | None, admin_token: str | None) -> bool:
    return bool(admin_url and admin_url.strip() and admin_token and admin_token.strip())


def build_remote_probe_command(
    remote_probe_dir: str,
    server_url: str,
    run_tag: str,
    use_admin_channel_probe: bool,
) -> str:
    mode = "external-channel-sync" if use_admin_channel_probe else "client-channel-sync"
    return (
        f'dotnet "{remote_probe_dir}\\bin\\Release\\net8.0\\WinRealUserProbe.dll" '
        f"{shlex.quote(server_url)} {shlex.quote(run_tag)} {mode}"
    )


def create_admin_probe_channel(
    admin_url: str,
    admin_token: str,
    parent_id: str,
    name: str,
    timeout: float = 10.0,
) -> tuple[str | None, str]:
    url = f"{admin_url.strip().rstrip('/')}/api/v1/admin/channels"
    try:
        st, body = rest_json(
            "POST",
            url,
            body={
                "parent_id": parent_id,
                "name": name,
                "description": "Temporary QA sync probe",
            },
            timeout=timeout,
            bearer_token=admin_token,
        )
    except Exception as exc:
        return None, redact_secret(f"admin channel create error: {exc}", admin_token)
    if st in (200, 201) and isinstance(body, dict) and body.get("id"):
        return str(body["id"]), ""
    detail = redact_secret(str(body)[:160], admin_token)
    return None, f"admin channel create failed: HTTP {st} {detail}".strip()


def delete_admin_probe_channel(
    admin_url: str,
    admin_token: str,
    channel_id: str,
    timeout: float = 10.0,
) -> tuple[bool, str]:
    encoded_id = urllib.parse.quote(channel_id, safe="")
    url = f"{admin_url.strip().rstrip('/')}/api/v1/admin/channels/{encoded_id}"
    try:
        st, body = rest_json("DELETE", url, timeout=timeout, bearer_token=admin_token)
    except Exception as exc:
        return False, redact_secret(f"admin channel delete error: {exc}", admin_token)
    if st in (200, 204, 404):
        return True, ""
    detail = redact_secret(str(body)[:160], admin_token)
    return False, f"admin channel delete failed: HTTP {st} {detail}".strip()


def build_event_log_check_ps(win_dir: str, crash_lookback_hours: float = 24.0) -> str:
    if not math.isfinite(crash_lookback_hours) or crash_lookback_hours < 0:
        raise ValueError("crash_lookback_hours must be finite and non-negative")
    safe_dir = win_dir.strip().replace("'", "''")
    lookback_expr = (
        f"(Get-Date).ToUniversalTime().AddHours(-{crash_lookback_hours:g})"
        if crash_lookback_hours > 0
        else "$null"
    )
    return (
        f"$d = '{safe_dir}'; "
        "$normDir = $d.Trim().Replace('/', '\\').TrimEnd('\\'); "
        "if ($normDir -match '^[A-Za-z]:$') { $normDir = $normDir + '\\' }; "
        "$sep = if ($normDir.EndsWith('\\')) { '' } else { '\\\\' }; "
        "$targetRegex = '(?i)(?<![A-Za-z0-9_\\\\/.-])' + [regex]::Escape($normDir) + $sep + "
        "'(?:Mumbo\\.Windows\\.exe|mumbo_core\\.dll|mumbo_voice\\.dll)(?![A-Za-z0-9_.-])'; "
        "$anyMumboRegex = '(?i)(?:Mumbo\\.Windows\\.exe|mumbo_core\\.dll|mumbo_voice\\.dll)'; "
        "$exePath = Join-Path $normDir 'Mumbo.Windows.exe'; "
        "$exe = Test-Path -LiteralPath $exePath; "
        "$core = Test-Path -LiteralPath (Join-Path $normDir 'mumbo_core.dll'); "
        "$voice = Test-Path -LiteralPath (Join-Path $normDir 'mumbo_voice.dll'); "
        f"$lookbackCutoff = {lookback_expr}; "
        "$exeCutoff = $null; "
        "if ($exe) { "
        "$exeItem = Get-Item -LiteralPath $exePath -ErrorAction SilentlyContinue; "
        "if ($null -ne $exeItem) { $exeCutoff = $exeItem.LastWriteTimeUtc } "
        "}; "
        "$cutoff = $lookbackCutoff; "
        "if ($null -ne $exeCutoff -and ($null -eq $cutoff -or $exeCutoff -gt $cutoff)) { $cutoff = $exeCutoff }; "
        "$events = Get-WinEvent -FilterHashtable @{LogName='Application'; Level=1,2} -MaxEvents 200 -ErrorAction SilentlyContinue; "
        "$cnt = 0; $stale = 0; $otherDir = 0; "
        "foreach ($ev in @($events)) { "
        "if ($null -eq $ev) { continue }; "
        "$msgNorm = ([string]$ev.Message).Replace('/', '\\'); "
        "if ($msgNorm -match $targetRegex) { "
        "$evTimeUtc = if ($null -ne $ev.TimeCreated) { $ev.TimeCreated.ToUniversalTime() } else { $null }; "
        "if ($null -ne $cutoff -and $null -ne $evTimeUtc -and $evTimeUtc -lt $cutoff) { $stale++ } else { $cnt++ } "
        "} elseif ($msgNorm -match $anyMumboRegex) { "
        "$otherDir++ "
        "} "
        "}; "
        'Write-Output ("FILES=$exe,$core,$voice;CRASHES=$cnt;STALE_CRASHES=$stale;OTHER_DIR_CRASHES=$otherDir")'
    )


def parse_event_log_check_output(stdout: str, returncode: int) -> tuple[bool, str]:
    line = next((l.strip() for l in stdout.splitlines() if l.startswith("FILES=")), "")
    if not line:
        return False, f"Could not inspect Windows exe/event log (rc={returncode})"
    parts = dict(item.split("=", 1) for item in line.split(";") if "=" in item)
    files_ok = parts.get("FILES") == "True,True,True"
    crashes = int(parts.get("CRASHES", "0") or "0")
    stale_crashes = int(parts.get("STALE_CRASHES", "0") or "0")
    other_dir_crashes = int(parts.get("OTHER_DIR_CRASHES", "0") or "0")
    detail = (
        f"files_present={files_ok}, recent_app_eventlog_crashes={crashes}, "
        f"filtered_stale_crashes={stale_crashes}, filtered_out_of_scope_crashes={other_dir_crashes}"
    )
    return files_ok and crashes == 0, detail


def check_event_log_and_exe(
    win_host: str,
    win_dir: str,
    crash_lookback_hours: float = 24.0,
) -> tuple[bool, str]:
    ps = build_event_log_check_ps(win_dir, crash_lookback_hours=crash_lookback_hours)
    enc = base64.b64encode(ps.encode("utf-16le")).decode("ascii")
    res = run_ssh(win_host, f"powershell -NoProfile -EncodedCommand {enc}", timeout=30)
    return parse_event_log_check_output(res.stdout, res.returncode)


def ps_single_quote(value: str) -> str:
    """Quote a string as a PowerShell single-quoted literal (safe against injection and spaces)."""
    return "'" + _PS_SINGLE_QUOTES_RE.sub(lambda m: m.group(0) * 2, value) + "'"


_PS_STDIN_LOADER = (
    "$ProgressPreference='SilentlyContinue';"
    "[Console]::OutputEncoding=[System.Text.UTF8Encoding]::new($false);"
    "$s=[Text.Encoding]::Unicode.GetString("
    "[Convert]::FromBase64String([Console]::In.ReadToEnd()));"
    "&([scriptblock]::Create($s))"
)


def encode_ps_command(script: str) -> str:
    """Encode a short PowerShell script as a Base64 UTF-16LE -EncodedCommand invocation."""
    enc = base64.b64encode(script.encode("utf-16le")).decode("ascii")
    return f"powershell -NoProfile -NonInteractive -EncodedCommand {enc}"


def encode_ps_stdin_call(script: str) -> tuple[str, str]:
    """Build a short -EncodedCommand loader plus line-wrapped Base64 UTF-16LE stdin payload.

    Avoids Windows cmd.exe's 8191-character command-line limit while preserving full Unicode fidelity.
    """
    loader_cmd = encode_ps_command(_PS_STDIN_LOADER)
    payload = base64.encodebytes(script.encode("utf-16le")).decode("ascii")
    return loader_cmd, payload


def clean_win_dir(win_dir: str) -> str:
    """Normalize separators and trim trailing slashes from a Windows directory path."""
    cleaned = win_dir.strip().replace("/", "\\")
    is_unc = cleaned.startswith(r"\\")
    cleaned = re.sub(r"\\+", r"\\", cleaned)
    if is_unc and not cleaned.startswith(r"\\"):
        cleaned = "\\" + cleaned
    stripped = cleaned.rstrip("\\")
    if not stripped and is_unc:
        return r"\\"
    if re.fullmatch(r"[A-Za-z]:", stripped):
        return stripped + "\\"
    return stripped


def _normalize_win_path_preserve_unc(path: str) -> str:
    return clean_win_dir(path.strip().strip('"').strip("'")).lower()


def parse_iso_utc(raw: str | None) -> datetime | None:
    """Parse an ISO-8601 timestamp (including 7-digit Windows ticks) into aware UTC datetime."""
    if not raw or not isinstance(raw, str):
        return None
    text = raw.strip()
    if not text:
        return None
    if text.endswith("Z"):
        text = text[:-1] + "+00:00"
    text = _ISO_FRAC_RE.sub(r"\1", text)
    try:
        dt = datetime.fromisoformat(text)
    except ValueError:
        return None
    if dt.tzinfo is None:
        return dt.replace(tzinfo=timezone.utc)
    return dt.astimezone(timezone.utc)


def resolve_gui_cpu_spin_threshold_ms(
    sample_seconds: float,
    explicit_threshold_ms: float | None = None,
) -> float:
    """Resolve the CPU delta spin threshold in milliseconds for the configured sample window."""
    if explicit_threshold_ms is not None:
        return float(explicit_threshold_ms)
    return round(float(sample_seconds) * 1000.0 * DEFAULT_GUI_CPU_SPIN_RATIO, 2)


def _as_list(value: Any) -> list[Any]:
    if value is None:
        return []
    if isinstance(value, list):
        return value
    return [value]


def _extract_json_line(stdout: str, prefix: str) -> dict[str, Any] | None:
    for line in stdout.splitlines():
        stripped = line.strip()
        if stripped.startswith(prefix):
            parsed = json.loads(stripped[len(prefix) :])
            if isinstance(parsed, dict):
                return parsed
    return None


def _normalize_text_for_path_match(text: str) -> str:
    """Normalize slashes and casing while preserving UNC prefixes and collapsing internal duplicates."""
    norm = text.replace("/", "\\").lower()
    return re.sub(
        r"(^|[\s\"'(=,;])(\\\\+)|(\\{2,})",
        lambda m: (m.group(1) + r"\\") if m.group(2) else "\\",
        norm,
    )


def _event_matches_target(
    event_id: int,
    combined_text: str,
    win_dir: str,
    exe_name: str,
) -> bool:
    norm_dir = _normalize_win_path_preserve_unc(win_dir)
    sep = "" if norm_dir.endswith("\\") else "\\"
    exe_lower = exe_name.lower()
    expected_exe = f"{norm_dir}{sep}{exe_lower}"
    norm_text = _normalize_text_for_path_match(combined_text)

    exe_boundary = rf"(?<![\w.-]){re.escape(exe_lower)}(?![\w.-])"
    if not re.search(exe_boundary, norm_text):
        return False

    header_paths = [m.group(1).strip() for m in _EVENT_PATH_HEADER_RE.finditer(combined_text)]
    if header_paths:
        for hp in header_paths:
            if _normalize_win_path_preserve_unc(hp) == expected_exe:
                return True
        return False

    expected_re = rf"(?<![\w\\/:.-]){re.escape(expected_exe)}(?![\w.-])"
    if re.search(expected_re, norm_text):
        return True

    # If the event references any other full path ending with the target exe, exclude it.
    any_full_path_re = rf"(?:[a-z]:\\|\\\\)[^\r\n\"'<>|;]*?{re.escape(exe_lower)}(?![\w.-])"
    if re.search(any_full_path_re, norm_text):
        return False

    # Event ID 1000 (Application Error) always carries a faulting application path on Windows.
    # Event IDs 1002 (Application Hang) and 1026 (.NET Runtime) may omit the directory path.
    return event_id in (1002, 1026)


def filter_app_events(
    events: list[dict[str, Any]],
    win_dir: str,
    min_timestamp_utc: datetime | None,
    exe_name: str = GUI_TARGET_EXE,
) -> list[dict[str, Any]]:
    """Filter Windows Application Event Log entries to crash/hang IDs 1000, 1002, 1026.

    Strictly scopes entries to <win-dir> (when a full path is present, and always for Event ID 1000)
    and rejects entries older than min_timestamp_utc or with unparseable timestamps.
    """
    matched: list[dict[str, Any]] = []
    for raw in _as_list(events):
        if not isinstance(raw, dict):
            continue
        try:
            event_id = int(raw.get("id", -1))
        except (TypeError, ValueError):
            continue
        if event_id not in RELEVANT_EVENT_IDS:
            continue

        event_ts = parse_iso_utc(raw.get("time_created"))
        if min_timestamp_utc is not None:
            if event_ts is None or event_ts < min_timestamp_utc:
                continue

        message = str(raw.get("message") or "")
        props = "\n".join(str(p) for p in _as_list(raw.get("properties")) if p is not None)
        combined = f"{message}\n{props}" if props else message
        if not _event_matches_target(event_id, combined, win_dir, exe_name):
            continue

        matched.append(
            {
                "id": event_id,
                "time_created": event_ts.isoformat() if event_ts else str(raw.get("time_created") or ""),
                "provider": str(raw.get("provider") or ""),
                "message": message.strip(),
            }
        )
    return matched


def _format_matched_events(events: list[dict[str, Any]]) -> str:
    if not events:
        return "0"
    parts = []
    for ev in events[:3]:
        provider = ev.get("provider") or "Application"
        parts.append(f"Id={ev['id']}({provider}@{ev['time_created']})")
    suffix = f" (+{len(events) - 3} more)" if len(events) > 3 else ""
    return f"{len(events)} [{', '.join(parts)}{suffix}]"


def _format_top_threads(top_threads: list[dict[str, Any]], limit: int = 3) -> str:
    valid: list[dict[str, Any]] = [t for t in _as_list(top_threads) if isinstance(t, dict)]
    if not valid:
        return "none"
    valid.sort(
        key=lambda t: (float(t.get("cpu_delta_ms", 0.0) or 0.0), float(t.get("total_cpu_ms", 0.0) or 0.0)),
        reverse=True,
    )
    parts = []
    for t in valid[:limit]:
        tid = t.get("id", "?")
        delta = float(t.get("cpu_delta_ms", 0.0) or 0.0)
        total = float(t.get("total_cpu_ms", 0.0) or 0.0)
        state = str(t.get("thread_state") or "Unknown")
        wait_reason = str(t.get("wait_reason") or "")
        state_str = f"{state}/{wait_reason}" if wait_reason else state
        parts.append(f"tid={tid} cpu_delta={delta:.0f}ms total={total:.0f}ms state={state_str}")
    return "; ".join(parts)


def evaluate_gui_startup_sample(
    sample: dict[str, Any],
    win_dir: str,
    min_timestamp_utc: datetime | None = None,
    cpu_spin_threshold_ms: float = DEFAULT_GUI_CPU_SPIN_THRESHOLD_MS,
    sample_window_ms: float | None = None,
) -> CheckResult:
    """Evaluate a sampled interactive GUI startup payload and return the W-U0b CheckResult."""
    gate_code = "W-U0b"
    gate_name = "Windows GUI Startup Responsiveness"

    effective_min_ts = min_timestamp_utc
    if effective_min_ts is None:
        effective_min_ts = parse_iso_utc(sample.get("launch_time_utc")) or parse_iso_utc(
            sample.get("binary_mtime_utc")
        )
    matched_events = filter_app_events(_as_list(sample.get("events")), win_dir, effective_min_ts)
    events_summary = _format_matched_events(matched_events)

    if sample.get("launched") is False:
        err = str(sample.get("launch_error") or "unknown launch error")
        return CheckResult(
            gate_code,
            gate_name,
            False,
            f"Failed to launch {GUI_TARGET_EXE} in interactive session: {err}; app_events={events_summary}",
        )

    running = bool(sample.get("running"))
    pid = sample.get("pid")
    session_id = sample.get("session_id")
    hwnd = sample.get("main_window_handle")
    exit_code = sample.get("exit_code")

    if not running or pid is None or int(pid) <= 0:
        exit_detail = f", exit_code={exit_code}" if exit_code is not None else ""
        return CheckResult(
            gate_code,
            gate_name,
            False,
            f"{GUI_TARGET_EXE} exited early or failed to stay running (pid={pid}{exit_detail}); app_events={events_summary}",
        )

    pid_int = int(pid)
    if session_id is None or int(session_id) <= 0:
        return CheckResult(
            gate_code,
            gate_name,
            False,
            f"{GUI_TARGET_EXE} running outside interactive desktop session (PID={pid_int}, SessionId={session_id}); app_events={events_summary}",
        )
    session_int = int(session_id)

    cpu_delta_raw = sample.get("cpu_delta_ms")
    if cpu_delta_raw is None:
        cpu_start = sample.get("cpu_start_ms")
        cpu_end = sample.get("cpu_end_ms")
        if cpu_start is not None and cpu_end is not None:
            try:
                cpu_delta_raw = float(cpu_end) - float(cpu_start)
            except (TypeError, ValueError):
                return CheckResult(
                    gate_code,
                    gate_name,
                    False,
                    f"Invalid CPU sample delta values (PID={pid_int}, SessionId={session_int}, hwnd={hwnd}); app_events={events_summary}",
                )

    if cpu_delta_raw is None:
        return CheckResult(
            gate_code,
            gate_name,
            False,
            f"Missing CPU sample delta (PID={pid_int}, SessionId={session_int}, hwnd={hwnd}); app_events={events_summary}",
        )

    try:
        cpu_delta_ms = float(cpu_delta_raw)
    except (TypeError, ValueError):
        return CheckResult(
            gate_code,
            gate_name,
            False,
            f"Invalid CPU sample delta {cpu_delta_raw!r} (PID={pid_int}, SessionId={session_int}, hwnd={hwnd}); app_events={events_summary}",
        )
    if not math.isfinite(cpu_delta_ms):
        return CheckResult(
            gate_code,
            gate_name,
            False,
            f"Non-finite CPU sample delta {cpu_delta_raw!r} (PID={pid_int}, SessionId={session_int}, hwnd={hwnd}); app_events={events_summary}",
        )
    window_raw = sample_window_ms if sample_window_ms is not None else sample.get("sample_window_ms")
    try:
        window_ms = float(window_raw) if window_raw is not None else (DEFAULT_GUI_SAMPLE_SECONDS * 1000.0)
    except (TypeError, ValueError):
        window_ms = DEFAULT_GUI_SAMPLE_SECONDS * 1000.0
    if not math.isfinite(window_ms) or window_ms <= 0:
        window_ms = DEFAULT_GUI_SAMPLE_SECONDS * 1000.0
    top_threads_summary = _format_top_threads(_as_list(sample.get("top_threads")))
    cpu_spin = cpu_delta_ms >= cpu_spin_threshold_ms

    # Note: MainWindowHandle == 0 is intentionally never treated as a failure because
    # SSH Session 0 cross-session inspection reports 0 even for healthy WinUI 3 windows.
    diag = (
        f"PID={pid_int}, SessionId={session_int}, "
        f"cpu_delta={cpu_delta_ms:.0f}ms/{window_ms:.0f}ms (threshold={cpu_spin_threshold_ms:.0f}ms), "
        f"hwnd={hwnd} (informational), app_events={events_summary}"
    )

    reasons: list[str] = []
    if cpu_spin:
        reasons.append(f"CPU spin detected; top_threads=[{top_threads_summary}]")
    if matched_events:
        reasons.append("Application crash/hang event detected")

    if reasons:
        return CheckResult(gate_code, gate_name, False, f"{'; '.join(reasons)}; {diag}")

    return CheckResult(gate_code, gate_name, True, diag)


def build_gui_probe_ps(
    win_dir: str,
    task_name: str,
    settle_seconds: float = DEFAULT_GUI_SETTLE_SECONDS,
    sample_seconds: float = DEFAULT_GUI_SAMPLE_SECONDS,
) -> str:
    """Build PowerShell script that launches <win-dir>\\Mumbo.Windows.exe interactively and samples health."""
    q_dir = ps_single_quote(clean_win_dir(win_dir))
    q_task = ps_single_quote(task_name)
    q_exe = ps_single_quote(GUI_TARGET_EXE)
    settle_ms = max(0, int(round(settle_seconds * 1000.0)))
    sample_ms = max(100, int(round(sample_seconds * 1000.0)))
    return f"""$ErrorActionPreference = 'Stop'
$winDir = {q_dir}
$taskName = {q_task}
$exeName = {q_exe}
$exePath = Join-Path -Path $winDir -ChildPath $exeName
$result = [ordered]@{{
    task_name = $taskName
    launched = $false
    running = $false
    pid = $null
    before_pids = @()
    session_id = $null
    main_window_handle = $null
    exit_code = $null
    cpu_start_ms = $null
    cpu_end_ms = $null
    cpu_delta_ms = $null
    sample_window_ms = $null
    top_threads = @()
    events = @()
    launch_time_utc = $null
    binary_mtime_utc = $null
    launch_error = $null
}}
if (-not (Test-Path -LiteralPath $exePath)) {{
    $result.launch_error = "Executable not found: $exePath"
    Write-Output ('GUI_PROBE_JSON:' + ($result | ConvertTo-Json -Depth 6 -Compress))
    return
}}
$result.binary_mtime_utc = (Get-Item -LiteralPath $exePath).LastWriteTimeUtc.ToString('o')
$targetPid = $null
$beforePids = @(Get-CimInstance Win32_Process -Filter "Name='$exeName'" -ErrorAction SilentlyContinue |
    Where-Object {{ $_.ExecutablePath -and ($_.ExecutablePath -ieq $exePath) }} |
    ForEach-Object {{ [int]$_.ProcessId }})
$result.before_pids = $beforePids
$launchUtc = (Get-Date).ToUniversalTime()
$result.launch_time_utc = $launchUtc.ToString('o')
try {{
    try {{
        $userId = (Get-CimInstance Win32_ComputerSystem -ErrorAction SilentlyContinue).UserName
        if ([string]::IsNullOrWhiteSpace($userId)) {{
            $exp = Get-CimInstance Win32_Process -Filter "Name='explorer.exe'" -ErrorAction SilentlyContinue |
                Where-Object {{ $_.SessionId -gt 0 }} |
                Select-Object -First 1
            if ($exp) {{
                $owner = Invoke-CimMethod -InputObject $exp -MethodName GetOwner -ErrorAction SilentlyContinue
                if ($owner -and $owner.User) {{
                    $userId = if ($owner.Domain) {{ "$($owner.Domain)\\$($owner.User)" }} else {{ $owner.User }}
                }}
            }}
        }}
        if ([string]::IsNullOrWhiteSpace($userId)) {{
            $userId = [System.Security.Principal.WindowsIdentity]::GetCurrent().Name
        }}
        $action = New-ScheduledTaskAction -Execute $exePath -WorkingDirectory $winDir
        $principal = New-ScheduledTaskPrincipal -UserId $userId -LogonType Interactive -RunLevel Limited
        $settings = New-ScheduledTaskSettingsSet -AllowStartIfOnBatteries -DontStopIfGoingOnBatteries -ExecutionTimeLimit (New-TimeSpan -Minutes 5)
        Register-ScheduledTask -TaskName $taskName -Action $action -Principal $principal -Settings $settings -Force | Out-Null
        Start-ScheduledTask -TaskName $taskName
        $result.launched = $true
        if ({settle_ms} -gt 0) {{
            Start-Sleep -Milliseconds {settle_ms}
        }}
        $procs = @(Get-CimInstance Win32_Process -Filter "Name='$exeName'" -ErrorAction SilentlyContinue |
            Where-Object {{ $_.ExecutablePath -and ($_.ExecutablePath -ieq $exePath) -and ($beforePids -notcontains [int]$_.ProcessId) }} |
            Sort-Object CreationDate -Descending)
        if ($procs.Count -gt 0) {{
            $targetPid = [int]$procs[0].ProcessId
            $result.pid = $targetPid
            $p = Get-Process -Id $targetPid -ErrorAction SilentlyContinue
            if ($p -and (-not $p.HasExited)) {{
                $sampleReady = $false
                $thr0 = @{{}}
                $cpu0 = 0.0
                try {{
                    $p.Refresh()
                    $result.running = $true
                    $result.session_id = [int]$p.SessionId
                    $result.main_window_handle = [int64]$p.MainWindowHandle
                    foreach ($th in $p.Threads) {{
                        try {{ $thr0[[int]$th.Id] = $th.TotalProcessorTime.TotalMilliseconds }} catch {{}}
                    }}
                    $cpu0 = $p.TotalProcessorTime.TotalMilliseconds
                    $sampleReady = $true
                }} catch {{
                    if ($p.HasExited) {{
                        $result.running = $false
                        try {{ $result.exit_code = [int]$p.ExitCode }} catch {{}}
                    }} else {{
                        $result.launch_error = $_.Exception.Message
                    }}
                }}
                if ($sampleReady) {{
                    $sw = [System.Diagnostics.Stopwatch]::StartNew()
                    Start-Sleep -Milliseconds {sample_ms}
                    try {{ $p.Refresh() }} catch {{}}
                    if ($p.HasExited) {{
                        $result.running = $false
                        try {{ $result.exit_code = [int]$p.ExitCode }} catch {{}}
                    }} else {{
                        $elapsed = $sw.Elapsed.TotalMilliseconds
                        try {{
                            $cpu1 = $p.TotalProcessorTime.TotalMilliseconds
                            $result.cpu_start_ms = [Math]::Round($cpu0, 2)
                            $result.cpu_end_ms = [Math]::Round($cpu1, 2)
                            $result.cpu_delta_ms = [Math]::Round(($cpu1 - $cpu0), 2)
                            $result.sample_window_ms = [Math]::Round($elapsed, 2)
                            $tstats = @()
                            foreach ($th in $p.Threads) {{
                                try {{
                                    $tid = [int]$th.Id
                                    $tot = $th.TotalProcessorTime.TotalMilliseconds
                                    $prev = if ($thr0.ContainsKey($tid)) {{ [double]$thr0[$tid] }} else {{ 0.0 }}
                                    $tstate = ''
                                    try {{ $tstate = [string]$th.ThreadState }} catch {{}}
                                    $wr = ''
                                    try {{
                                        if ($tstate -eq 'Wait') {{ $wr = [string]$th.WaitReason }}
                                    }} catch {{}}
                                    $tstats += [pscustomobject]@{{
                                        id = $tid
                                        cpu_delta_ms = [Math]::Round(($tot - $prev), 2)
                                        total_cpu_ms = [Math]::Round($tot, 2)
                                        thread_state = $tstate
                                        wait_reason = $wr
                                    }}
                                }} catch {{}}
                            }}
                            $result.top_threads = @($tstats | Sort-Object -Property @{{Expression={{ $_.cpu_delta_ms }}; Descending=$true}}, @{{Expression={{ $_.total_cpu_ms }}; Descending=$true}} | Select-Object -First 5)
                        }} catch {{
                            if ($p.HasExited) {{
                                $result.running = $false
                                try {{ $result.exit_code = [int]$p.ExitCode }} catch {{}}
                            }} else {{
                                $result.launch_error = $_.Exception.Message
                            }}
                        }}
                    }}
                }}
            }} elseif ($p) {{
                try {{ $result.exit_code = [int]$p.ExitCode }} catch {{}}
            }}
        }}
    }} catch {{
        $result.launch_error = $_.Exception.Message
    }}
    try {{
        $rawEvents = @(Get-WinEvent -FilterHashtable @{{ LogName = 'Application'; Id = 1000, 1002, 1026; StartTime = $launchUtc }} -MaxEvents 50 -ErrorAction SilentlyContinue)
        $collectedEvents = @()
        foreach ($ev in $rawEvents) {{
            if ($null -eq $ev) {{ continue }}
            try {{
                $msg = [string]$ev.Message
                if ($msg.Length -gt 4000) {{ $msg = $msg.Substring(0, 4000) }}
                $timeStr = if ($null -ne $ev.TimeCreated) {{ $ev.TimeCreated.ToUniversalTime().ToString('o') }} else {{ '' }}
                $collectedEvents += [ordered]@{{
                    id = [int]$ev.Id
                    time_created = $timeStr
                    provider = [string]$ev.ProviderName
                    message = $msg
                    properties = @($ev.Properties | Select-Object -First 20 | ForEach-Object {{ [string]$_.Value }})
                }}
            }} catch {{}}
        }}
        $result.events = $collectedEvents
    }} catch {{}}
}} finally {{
    try {{ Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue }} catch {{}}
    if ($null -ne $targetPid -and $targetPid -gt 0) {{
        try {{ Stop-Process -Id $targetPid -Force -ErrorAction SilentlyContinue }} catch {{}}
    }}
    try {{
        Get-CimInstance Win32_Process -Filter "Name='$exeName'" -ErrorAction SilentlyContinue |
            Where-Object {{ $_.ExecutablePath -and ($_.ExecutablePath -ieq $exePath) -and ($beforePids -notcontains [int]$_.ProcessId) }} |
            ForEach-Object {{ Stop-Process -Id ([int]$_.ProcessId) -Force -ErrorAction SilentlyContinue }}
    }} catch {{}}
    try {{ Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue }} catch {{}}
}}
Write-Output ('GUI_PROBE_JSON:' + ($result | ConvertTo-Json -Depth 6 -Compress))
"""


def build_gui_cleanup_ps(
    win_dir: str,
    task_name: str,
    pid: int | None = None,
    exclude_pids: list[int] | None = None,
) -> str:
    """Build PowerShell script that stops the test GUI process and unregisters the task.

    When exclude_pids is None (no pre-launch before_pids snapshot was obtained), skips
    the path-based process sweep so pre-existing same-directory processes are never killed.
    """
    q_dir = ps_single_quote(clean_win_dir(win_dir))
    q_task = ps_single_quote(task_name)
    q_exe = ps_single_quote(GUI_TARGET_EXE)
    pid_expr = str(int(pid)) if pid is not None and int(pid) > 0 else "$null"
    path_sweep_block = ""
    if exclude_pids is not None:
        excluded = ", ".join(str(int(x)) for x in exclude_pids if int(x) > 0)
        exclude_expr = f"@({excluded})" if excluded else "@()"
        path_sweep_block = f"""$excludePids = {exclude_expr}
try {{
    Get-CimInstance Win32_Process -Filter "Name='$exeName'" -ErrorAction SilentlyContinue |
        Where-Object {{ $_.ExecutablePath -and ($_.ExecutablePath -ieq $exePath) -and ($excludePids -notcontains [int]$_.ProcessId) }} |
        ForEach-Object {{ Stop-Process -Id ([int]$_.ProcessId) -Force -ErrorAction SilentlyContinue }}
}} catch {{}}
"""
    return f"""$ErrorActionPreference = 'SilentlyContinue'
$winDir = {q_dir}
$taskName = {q_task}
$exeName = {q_exe}
$exePath = Join-Path -Path $winDir -ChildPath $exeName
$targetPid = {pid_expr}
try {{ Stop-ScheduledTask -TaskName $taskName -ErrorAction SilentlyContinue }} catch {{}}
if ($null -ne $targetPid -and $targetPid -gt 0) {{
    try {{ Stop-Process -Id $targetPid -Force -ErrorAction SilentlyContinue }} catch {{}}
}}
{path_sweep_block}try {{ Unregister-ScheduledTask -TaskName $taskName -Confirm:$false -ErrorAction SilentlyContinue }} catch {{}}
Write-Output 'GUI_CLEANUP_OK'
"""


def run_gui_startup_probe(
    win_host: str,
    win_dir: str,
    run_tag: str,
    settle_seconds: float = DEFAULT_GUI_SETTLE_SECONDS,
    sample_seconds: float = DEFAULT_GUI_SAMPLE_SECONDS,
    cpu_spin_threshold_ms: float | None = None,
    ssh_runner: Callable[..., subprocess.CompletedProcess[str]] | None = None,
) -> CheckResult:
    """Launch real packaged Mumbo.Windows.exe interactively, check CPU spin / hangs, and always clean up."""
    runner = ssh_runner or run_ssh
    task_name = f"MumboQA-GUI-{run_tag}"
    threshold_ms = resolve_gui_cpu_spin_threshold_ms(sample_seconds, cpu_spin_threshold_ms)
    probe_timeout = max(45, int(round(settle_seconds + sample_seconds + 30)))
    target_pid: int | None = None
    # None = pre-launch snapshot unknown (forbid path-based sweep in fallback cleanup).
    before_pids: list[int] | None = None

    try:
        ps = build_gui_probe_ps(
            win_dir,
            task_name,
            settle_seconds=settle_seconds,
            sample_seconds=sample_seconds,
        )
        loader_cmd, payload = encode_ps_stdin_call(ps)
        res = runner(win_host, loader_cmd, timeout=probe_timeout, input_text=payload)
        try:
            sample = _extract_json_line(res.stdout or "", "GUI_PROBE_JSON:")
        except json.JSONDecodeError as exc:
            return CheckResult(
                "W-U0b",
                "Windows GUI Startup Responsiveness",
                False,
                f"Malformed GUI_PROBE_JSON output (rc={res.returncode}): {exc}",
            )
        if sample is None:
            return CheckResult(
                "W-U0b",
                "Windows GUI Startup Responsiveness",
                False,
                f"Could not inspect GUI startup health (rc={res.returncode})",
            )
        if sample.get("pid") is not None:
            try:
                target_pid = int(sample["pid"])
            except (TypeError, ValueError):
                target_pid = None
        if "before_pids" in sample and sample.get("before_pids") is not None:
            parsed_before: list[int] = []
            valid_before = True
            for bp in _as_list(sample.get("before_pids")):
                try:
                    parsed_before.append(int(bp))
                except (TypeError, ValueError):
                    valid_before = False
                    break
            if valid_before:
                before_pids = parsed_before

        return evaluate_gui_startup_sample(
            sample,
            win_dir,
            cpu_spin_threshold_ms=threshold_ms,
        )
    except subprocess.TimeoutExpired as exc:
        return CheckResult(
            "W-U0b",
            "Windows GUI Startup Responsiveness",
            False,
            f"GUI startup probe timed out after {exc.timeout}s",
        )
    finally:
        cleanup_ps = build_gui_cleanup_ps(
            win_dir,
            task_name,
            pid=target_pid,
            exclude_pids=before_pids,
        )
        try:
            cleanup_cmd, cleanup_payload = encode_ps_stdin_call(cleanup_ps)
            cleanup_res = runner(win_host, cleanup_cmd, timeout=20, input_text=cleanup_payload)
            if cleanup_res.returncode != 0:
                print(
                    f"WARN: GUI startup cleanup returned rc={cleanup_res.returncode} for task {task_name}",
                    file=sys.stderr,
                )
        except Exception as exc:
            print(
                f"WARN: GUI startup cleanup failed for task {task_name}: {exc}",
                file=sys.stderr,
            )


def inspect_sfu_audio(
    livekit_url: str,
    api_key: str,
    api_secret: str,
    room: str,
    client_a: str,
) -> CheckResult:
    try:
        resp = twirp_post(livekit_url, "ListParticipants", {"room": room}, api_key, api_secret)
    except Exception as exc:
        return CheckResult(
            "W-M1",
            "Real Mic Track Published at SFU",
            False,
            f"LiveKit ListParticipants failed for room '{room}': {exc}",
            "#191",
        )

    participants = resp.get("participants", []) or []
    match = next((p for p in participants if p.get("identity") == client_a), None)
    if match is None:
        present = [p.get("identity") for p in participants]
        return CheckResult(
            "W-M1",
            "Real Mic Track Published at SFU",
            False,
            f"Client A ({client_a}) NOT present in LiveKit room '{room}' (present={present})",
            "#191",
        )

    state = match.get("state", "UNKNOWN")
    tracks = match.get("tracks", []) or []
    audio_tracks = [
        t
        for t in tracks
        if str(t.get("type", "")).upper() in ("AUDIO", "0")
        and str(t.get("source", "")).upper() in ("MICROPHONE", "2", "")
    ]
    if state != "ACTIVE" or len(audio_tracks) < 1:
        return CheckResult(
            "W-M1",
            "Real Mic Track Published at SFU",
            False,
            f"Client A state={state}, total_tracks={len(tracks)}, audio_mic_tracks={len(audio_tracks)}",
            "#191",
        )

    return CheckResult(
        "W-M1",
        "Real Mic Track Published at SFU",
        True,
        f"Client A state={state}, published {len(audio_tracks)} AUDIO/MICROPHONE track(s)",
    )


def print_scorecard(checks: list[CheckResult]) -> None:
    print()
    print("=== Windows Real-User Release Gate Scorecard ===")
    print(f"{'Gate':<8} {'Status':<8} {'Check':<42} {'Issue':<8} Detail")
    print("-" * 115)
    for c in checks:
        badge = "✅ PASS" if c.passed else "❌ FAIL"
        hint = c.issue_hint if not c.passed else "-"
        print(f"{c.code:<8} {badge:<8} {c.name:<42} {hint:<8} {c.detail}")
    print("-" * 115)
    failed = [c for c in checks if not c.passed]
    if failed:
        print(f"VERDICT: BLOCKED ({len(failed)}/{len(checks)} gates failed — DO NOT HAND TO HUMANS)")
    else:
        print(f"VERDICT: READY ({len(checks)}/{len(checks)} gates passed)")


def drive_probe_io(
    stdout_stream: Any,
    stdin_stream: Any,
    timeout: int,
    admin_url: str | None,
    admin_token: str | None,
    on_ready_for_sfu: Any,
    kill_fn: Any = None,
) -> tuple[dict[str, Any] | None, CheckResult | None, list[str], str | None]:
    """Process probe stdout/stdin handshake without ever sending admin credentials remotely."""
    use_admin = should_use_admin_channel_probe(admin_url, admin_token)
    probe_results: dict[str, Any] | None = None
    sfu_check: CheckResult | None = None
    stdout_lines: list[str] = []
    active_sync_channel_id: str | None = None

    start = time.time()
    try:
        for raw_line in stdout_stream:
            line = raw_line.strip()
            stdout_lines.append(redact_secret(line, admin_token))
            if line.startswith("READY_FOR_CHANNEL_SYNC:"):
                reply_line = "CHANNEL_CREATE_FAILED:admin channel probe not configured\n"
                if use_admin and admin_url and admin_token:
                    try:
                        sync_req = json.loads(line[len("READY_FOR_CHANNEL_SYNC:") :])
                        parent_id = str(sync_req.get("root_id") or "root")
                        ch_name = str(sync_req.get("channel_name") or "")
                        if not ch_name:
                            reply_line = "CHANNEL_CREATE_FAILED:missing channel_name in sync probe request\n"
                        else:
                            cid, err = create_admin_probe_channel(admin_url, admin_token, parent_id, ch_name)
                            if cid:
                                active_sync_channel_id = cid
                                reply_line = f"CHANNEL_CREATED:{cid}\n"
                            else:
                                reply_line = f"CHANNEL_CREATE_FAILED:{err}\n"
                    except Exception as exc:
                        reply_line = f"CHANNEL_CREATE_FAILED:{redact_secret(str(exc), admin_token)}\n"
                if stdin_stream is not None:
                    try:
                        stdin_stream.write(reply_line)
                        stdin_stream.flush()
                    except BrokenPipeError:
                        pass
            elif line == "CHANNEL_SYNC_DONE":
                if active_sync_channel_id and use_admin and admin_url and admin_token:
                    ok, err = delete_admin_probe_channel(admin_url, admin_token, active_sync_channel_id)
                    if ok:
                        active_sync_channel_id = None
                    else:
                        print(f"WARN: {err}", file=sys.stderr)
            elif line.startswith("READY_FOR_SFU:"):
                ready_info = json.loads(line[len("READY_FOR_SFU:") :])
                sfu_check = on_ready_for_sfu(ready_info)
                if stdin_stream is not None:
                    try:
                        stdin_stream.write("CONTINUE\n")
                        stdin_stream.flush()
                    except BrokenPipeError:
                        pass
            elif line.startswith("RESULT_JSON:"):
                probe_results = json.loads(line[len("RESULT_JSON:") :])
            if time.time() - start > timeout:
                if kill_fn is not None:
                    kill_fn()
                break
    except Exception:
        if active_sync_channel_id and use_admin and admin_url and admin_token:
            delete_admin_probe_channel(admin_url, admin_token, active_sync_channel_id)
            active_sync_channel_id = None
        raise

    return probe_results, sfu_check, stdout_lines, active_sync_channel_id


def parse_args() -> argparse.Namespace:
    p = argparse.ArgumentParser(description="Windows real-user 2-client Mumbo release gate probe")
    p.add_argument("--win-host", required=True, help="SSH destination for Windows host (e.g. <WIN_SSH_TARGET>)")
    p.add_argument("--win-dir", required=True, help="Path to extracted Windows preview directory on remote host")
    p.add_argument("--server-url", default="http://127.0.0.1:8080", help="Mumbo control-plane base URL")
    p.add_argument("--livekit-url", default="http://127.0.0.1:7880", help="LiveKit HTTP/WS URL for Twirp checks")
    p.add_argument("--livekit-key", default=os.environ.get("LIVEKIT_API_KEY", "devkey"), help="LiveKit API key")
    p.add_argument(
        "--livekit-secret",
        default=os.environ.get("LIVEKIT_API_SECRET", "secret"),
        help="LiveKit API secret",
    )
    p.add_argument(
        "--admin-url",
        default="http://127.0.0.1:8090",
        help="Admin API base URL (MUMBO_ADMIN_LISTEN_ADDR)",
    )
    p.add_argument(
        "--admin-token",
        default=os.environ.get("MUMBO_ADMIN_BOOTSTRAP_TOKEN"),
        help="Admin bearer token used for W-U1 probe channel sync and leftover cleanup",
    )
    p.add_argument(
        "--crash-lookback-hours",
        type=float,
        default=24.0,
        help="W-U0 Application Event Log lookback window in hours (0 uses only Mumbo.Windows.exe timestamp).",
    )
    p.add_argument("--timeout", type=int, default=120, help="Overall probe timeout in seconds")
    p.add_argument(
        "--perf-output",
        default="",
        help="Optional path to save Windows Private Working Set & CPU sample JSON while clients are joined (reuses scripts/perf_budget.py).",
    )
    p.add_argument(
        "--perf-process-name",
        default="dotnet",
        help="Process name to sample when --perf-output is set (default: dotnet for WinRealUserProbe).",
    )
    p.add_argument(
        "--gui-settle-seconds",
        type=float,
        default=DEFAULT_GUI_SETTLE_SECONDS,
        help="Seconds to wait after launching Mumbo.Windows.exe interactively before sampling CPU.",
    )
    p.add_argument(
        "--gui-sample-seconds",
        type=float,
        default=DEFAULT_GUI_SAMPLE_SECONDS,
        help="Seconds between the two TotalProcessorTime samples for W-U0b GUI responsiveness.",
    )
    p.add_argument(
        "--gui-cpu-spin-ms",
        type=float,
        default=None,
        help="CPU delta failure threshold in ms over --gui-sample-seconds (defaults to 75%% of window, e.g. 1500ms for 2s).",
    )
    args = p.parse_args()
    if not math.isfinite(args.crash_lookback_hours) or args.crash_lookback_hours < 0:
        p.error("--crash-lookback-hours must be a finite non-negative number")
    if not math.isfinite(args.gui_settle_seconds) or args.gui_settle_seconds < 0:
        p.error("--gui-settle-seconds must be a finite non-negative number")
    if not math.isfinite(args.gui_sample_seconds) or args.gui_sample_seconds <= 0:
        p.error("--gui-sample-seconds must be a finite positive number")
    if args.gui_cpu_spin_ms is not None and (not math.isfinite(args.gui_cpu_spin_ms) or args.gui_cpu_spin_ms <= 0):
        p.error("--gui-cpu-spin-ms must be a finite positive number")
    return args


def main() -> int:
    args = parse_args()
    run_tag = secrets.token_hex(4)
    remote_probe_dir = f"C:\\Users\\Public\\mumbo-win-probe-{run_tag}"
    probe_dir_res = run_ssh(args.win_host, f"echo %TEMP%\\mumbo-win-probe-{run_tag}")
    resolved_dir = probe_dir_res.stdout.strip().splitlines()[-1].strip() if probe_dir_res.stdout.strip() else ""
    if resolved_dir and ":\\" in resolved_dir:
        remote_probe_dir = resolved_dir
    remote_probe_scp = remote_probe_dir.replace("\\", "/")

    checks: list[CheckResult] = []
    cleanup_channel_prefix = f"qa-sync-{run_tag}"
    use_admin_channel_probe = should_use_admin_channel_probe(args.admin_url, args.admin_token)
    pending_sync_channel_id: str | None = None

    exe_ok, exe_detail = check_event_log_and_exe(
        args.win_host,
        args.win_dir,
        crash_lookback_hours=args.crash_lookback_hours,
    )
    try:
        gui_check = run_gui_startup_probe(
            args.win_host,
            args.win_dir,
            run_tag,
            settle_seconds=args.gui_settle_seconds,
            sample_seconds=args.gui_sample_seconds,
            cpu_spin_threshold_ms=args.gui_cpu_spin_ms,
        )
    except Exception as exc:
        gui_check = CheckResult(
            "W-U0b",
            "Windows GUI Startup Responsiveness",
            False,
            f"GUI startup probe error: {exc}",
        )

    local_tmp = tempfile.mkdtemp(prefix="mumbo-win-ru-")
    try:
        csproj_path = os.path.join(local_tmp, "WinRealUserProbe.csproj")
        prog_path = os.path.join(local_tmp, "Program.cs")
        with open(csproj_path, "w", encoding="utf-8") as f:
            f.write(render_csproj(args.win_dir))
        with open(prog_path, "w", encoding="utf-8") as f:
            f.write(CSHARP_PROGRAM)

        mk = run_ssh(args.win_host, f'mkdir "{remote_probe_dir}" 2>nul & echo OK')
        if mk.returncode != 0:
            raise RuntimeError(f"Failed creating remote probe dir: {mk.stderr or mk.stdout}")

        scp = subprocess.run(
            ["scp", "-q", csproj_path, prog_path, f"{args.win_host}:{remote_probe_scp}/"],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            timeout=30,
        )
        if scp.returncode != 0:
            raise RuntimeError(f"SCP upload failed: {scp.stderr or scp.stdout}")

        build = run_ssh(
            args.win_host,
            f'dotnet build "{remote_probe_dir}\\WinRealUserProbe.csproj" -c Release --nologo -v quiet',
            timeout=args.timeout,
        )
        if build.returncode != 0:
            raise RuntimeError(f"Probe build failed:\n{build.stdout}\n{build.stderr}")

        probe_cmd = build_remote_probe_command(
            remote_probe_dir,
            args.server_url,
            run_tag,
            use_admin_channel_probe=use_admin_channel_probe,
        )
        proc = subprocess.Popen(
            [
                "ssh",
                "-o",
                "BatchMode=yes",
                args.win_host,
                probe_cmd,
            ],
            stdin=subprocess.PIPE,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            encoding="utf-8",
            errors="replace",
            bufsize=1,
        )

        def read_stderr(stream: Any, bucket: list[str]) -> None:
            for line in stream:
                bucket.append(redact_secret(line, args.admin_token))

        stderr_lines: list[str] = []
        err_thread = threading.Thread(target=read_stderr, args=(proc.stderr, stderr_lines), daemon=True)
        err_thread.start()

        def handle_ready_for_sfu(ready_info: dict[str, Any]) -> CheckResult:
            sfu_result = inspect_sfu_audio(
                args.livekit_url,
                args.livekit_key,
                args.livekit_secret,
                str(ready_info["room"]),
                str(ready_info["client_a"]),
            )
            if args.perf_output:
                try:
                    import perf_budget

                    perf_sample = perf_budget.sample_process_tree(
                        platform="windows-x64",
                        win_host=args.win_host,
                        process_name=args.perf_process_name,
                        duration_seconds=3.0,
                        interval_seconds=1.0,
                    )
                    with open(args.perf_output, "w", encoding="utf-8") as pf:
                        json.dump(perf_sample, pf, indent=2)
                        pf.write("\n")
                except Exception as exc:
                    print(f"WARN: optional perf sampling failed: {exc}", file=sys.stderr)
            return sfu_result

        assert proc.stdout is not None
        probe_results, sfu_check, stdout_lines, pending_sync_channel_id = drive_probe_io(
            stdout_stream=proc.stdout,
            stdin_stream=proc.stdin,
            timeout=args.timeout,
            admin_url=args.admin_url,
            admin_token=args.admin_token,
            on_ready_for_sfu=handle_ready_for_sfu,
            kill_fn=proc.kill,
        )

        proc.wait(timeout=15)
        err_thread.join(timeout=5)

        if probe_results is None:
            raise RuntimeError(
                f"Probe exited without RESULT_JSON (rc={proc.returncode}).\n"
                "STDOUT:\n" + "\n".join(stdout_lines[-20:]) + "\n"
                "STDERR:\n" + "".join(stderr_lines[-20:])
            )

        if "FATAL" in probe_results:
            raise RuntimeError(f"Probe fatal exception:\n{probe_results['FATAL']}")

        u0 = probe_results.get("W-U0", {})
        u0_ok = bool(u0.get("passed")) and exe_ok
        checks.append(
            CheckResult(
                "W-U0",
                "Windows Release Health",
                u0_ok,
                (
                    f"core={u0.get('core_version')}, voice={u0.get('voice_version')} "
                    f"({u0.get('backend_a')}/{u0.get('backend_b')}), {exe_detail}"
                ),
            )
        )
        checks.append(gui_check)

        u1 = probe_results.get("W-U1", {})
        checks.append(
            CheckResult(
                "W-U1",
                "Real-Time Channel Sync (No Refresh)",
                bool(u1.get("passed")),
                str(u1.get("detail", "")),
                "#190",
            )
        )

        u2 = probe_results.get("W-U2", {})
        checks.append(
            CheckResult(
                "W-U2",
                "Direct Channel Switch (No Leave)",
                bool(u2.get("passed")),
                str(u2.get("detail", "")),
                "#193",
            )
        )

        u3 = probe_results.get("W-U3", {})
        checks.append(
            CheckResult(
                "W-U3",
                "Real 2-User Mutual Visibility",
                bool(u3.get("passed")),
                str(u3.get("detail", "")),
                "#192",
            )
        )

        if sfu_check is None:
            sfu_check = CheckResult(
                "W-M1",
                "Real Mic Track Published at SFU",
                False,
                "Probe never reached READY_FOR_SFU state",
                "#191",
            )
        checks.append(sfu_check)

    finally:
        if pending_sync_channel_id and use_admin_channel_probe and args.admin_url and args.admin_token:
            delete_admin_probe_channel(args.admin_url, args.admin_token, pending_sync_channel_id)
            pending_sync_channel_id = None

        try:
            st, body = rest_json("GET", f"{args.server_url.rstrip('/')}/api/v1/channels")
            if st == 200 and isinstance(body, dict):
                for ch in body.get("channels", []):
                    name = str(ch.get("name", ""))
                    cid = str(ch.get("id", ""))
                    if name.startswith(cleanup_channel_prefix) and cid:
                        rest_json(
                            "DELETE",
                            f"{args.admin_url.rstrip('/')}/api/v1/admin/channels/{urllib.parse.quote(cid, safe='')}",
                            bearer_token=args.admin_token,
                        )
        except Exception:
            pass

        try:
            run_ssh(args.win_host, f'if exist "{remote_probe_dir}" rmdir /s /q "{remote_probe_dir}"', timeout=20)
        except Exception:
            pass

        shutil.rmtree(local_tmp, ignore_errors=True)

    print_scorecard(checks)
    return 0 if all(c.passed for c in checks) else 1


if __name__ == "__main__":
    sys.exit(main())
