#!/usr/bin/env python3
"""Desktop client resource benchmark and package size budget checker.

Zero third-party dependencies (Python 3 stdlib only).

Modes:
  size     Measure compressed and unpacked package size for a desktop artifact
           (or directory) and compare against scripts/perf_budgets.json.
  runtime  Sample a running process tree (incl. child processes) for platform-
           native memory and CPU, OR evaluate a recorded metrics JSON file
           (single run or multi-run medians) against scripts/perf_budgets.json.

Platform-native memory metrics:
  - windows-x64 : Private Working Set (Win32_PerfFormattedData_PerfProc_Process.WorkingSetPrivate)
  - macos-arm64 : Physical Footprint (`footprint -f bytes` / `vmmap -summary`)
  - linux-x64   : Proportional Set Size (PSS from `/proc/<pid>/smaps_rollup` or `/proc/<pid>/smaps`)

Exit codes:
  0  All configured budgets passed (no errors).
  1  At least one budget exceeded, artifact missing/invalid, or error occurred.
"""

from __future__ import annotations

import argparse
import base64
import json
import os
import pathlib
import re
import statistics
import subprocess
import sys
import tarfile
import time
import zipfile
from dataclasses import asdict, dataclass
from typing import Any, Callable

SCHEMA_VERSION = 1
SUPPORTED_PLATFORMS = ("windows-x64", "macos-arm64", "linux-x64")
MIB = 1024 * 1024
KIB = 1024

DEFAULT_BUDGET_FILE = str(pathlib.Path(__file__).resolve().with_name("perf_budgets.json"))

PLATFORM_MEMORY_METRICS: dict[str, str] = {
    "windows-x64": "private_working_set",
    "macos-arm64": "physical_footprint",
    "linux-x64": "pss",
}

RUNTIME_BUDGET_KEYS: tuple[tuple[str, str, str], ...] = (
    ("cold_start_ms", "cold_start_ms_max", "ms"),
    ("idle_memory_mb", "idle_memory_mb_max", "MiB"),
    ("voice_5p_memory_mb", "voice_5p_memory_mb_max", "MiB"),
    ("voice_5p_60m_memory_mb", "voice_5p_60m_memory_mb_max", "MiB"),
    ("voice_5p_cpu_visible_pct", "voice_5p_cpu_visible_pct_max", "%"),
    ("voice_5p_cpu_minimized_pct", "voice_5p_cpu_minimized_pct_max", "%"),
)

_BYTE_UNITS: dict[str, int] = {
    "b": 1,
    "byte": 1,
    "bytes": 1,
    "k": KIB,
    "kb": KIB,
    "kib": KIB,
    "m": MIB,
    "mb": MIB,
    "mib": MIB,
    "g": KIB * MIB,
    "gb": KIB * MIB,
    "gib": KIB * MIB,
}


@dataclass
class CheckResult:
    metric: str
    actual: float | int | None
    limit: float | int | None
    comparator: str
    unit: str
    status: str  # pass | fail | skipped | unmeasured
    headroom: float | int | None = None
    note: str = ""


# ---------------------------------------------------------------------------
# Budget file loading and comparison helpers
# ---------------------------------------------------------------------------


def load_budget_file(path: str | pathlib.Path) -> dict[str, Any]:
    budget_path = pathlib.Path(path)
    if not budget_path.is_file():
        raise FileNotFoundError(f"Budget file not found: {budget_path}")
    data = json.loads(budget_path.read_text(encoding="utf-8"))
    if not isinstance(data, dict):
        raise ValueError(f"Budget file root must be a JSON object: {budget_path}")
    platforms = data.get("platforms")
    if not isinstance(platforms, dict):
        raise ValueError(f"Budget file missing 'platforms' object: {budget_path}")
    return data


def _parse_limit_spec(raw: Any) -> tuple[float | int | None, str]:
    """Parse a budget value: either None, number (<=), or {'limit': N, 'op': 'lt'|'lte'}."""
    if raw is None:
        return None, "lte"
    if isinstance(raw, (int, float)) and not isinstance(raw, bool):
        return raw, "lte"
    if isinstance(raw, dict):
        limit = raw.get("limit")
        op = str(raw.get("op", "lte")).lower()
        if op not in ("lt", "lte"):
            raise ValueError(f"Unsupported budget comparator op: {op!r}")
        if limit is None:
            return None, op
        if isinstance(limit, (int, float)) and not isinstance(limit, bool):
            return limit, op
    raise ValueError(f"Invalid budget limit spec: {raw!r}")


def compare_metric(
    metric: str,
    actual: float | int | None,
    raw_limit: Any,
    unit: str,
    *,
    fail_on_missing_budget: bool = False,
) -> CheckResult:
    limit, op = _parse_limit_spec(raw_limit)
    if actual is None:
        return CheckResult(
            metric=metric,
            actual=None,
            limit=limit,
            comparator=op,
            unit=unit,
            status="unmeasured",
        )
    if limit is None:
        return CheckResult(
            metric=metric,
            actual=actual,
            limit=None,
            comparator=op,
            unit=unit,
            status="fail" if fail_on_missing_budget else "skipped",
            note="no budget configured" if not fail_on_missing_budget else "missing required budget",
        )
    headroom: float | int
    if isinstance(actual, int) and isinstance(limit, int):
        headroom = limit - actual
    else:
        headroom = round(float(limit) - float(actual), 3)
    passed = actual < limit if op == "lt" else actual <= limit
    return CheckResult(
        metric=metric,
        actual=actual,
        limit=limit,
        comparator=op,
        unit=unit,
        status="pass" if passed else "fail",
        headroom=headroom,
    )


def compute_median(values: list[float]) -> float | None:
    if not values:
        return None
    return float(statistics.median(values))


# ---------------------------------------------------------------------------
# Package size measurement
# ---------------------------------------------------------------------------


def _is_zip_symlink(info: zipfile.ZipInfo) -> bool:
    mode = (info.external_attr >> 16) & 0o170000
    return mode == 0o120000


def inspect_directory_size(directory: str | pathlib.Path) -> tuple[int, int, list[tuple[str, int]]]:
    root = pathlib.Path(directory)
    total = 0
    count = 0
    entries: list[tuple[str, int]] = []
    for dirpath, _dirnames, filenames in os.walk(root, followlinks=False):
        for fname in filenames:
            fpath = pathlib.Path(dirpath) / fname
            if fpath.is_symlink():
                continue
            try:
                st = fpath.stat(follow_symlinks=False)
            except OSError:
                continue
            if not os.path.isfile(fpath):
                continue
            rel = fpath.relative_to(root).as_posix()
            total += st.st_size
            count += 1
            entries.append((rel, st.st_size))
    return total, count, entries


def inspect_zip_size(zip_path: str | pathlib.Path) -> tuple[int, int, list[tuple[str, int]]]:
    total = 0
    count = 0
    entries: list[tuple[str, int]] = []
    with zipfile.ZipFile(zip_path, "r") as zf:
        for info in zf.infolist():
            if info.is_dir() or _is_zip_symlink(info):
                continue
            total += info.file_size
            count += 1
            entries.append((info.filename, info.file_size))
    return total, count, entries


def inspect_tar_size(tar_path: str | pathlib.Path) -> tuple[int, int, list[tuple[str, int]]]:
    total = 0
    count = 0
    entries: list[tuple[str, int]] = []
    with tarfile.open(tar_path, "r:*") as tf:
        for member in tf.getmembers():
            if not member.isfile():
                continue
            total += member.size
            count += 1
            entries.append((member.name, member.size))
    return total, count, entries


def _is_tar_path(path: pathlib.Path) -> bool:
    name = path.name.lower()
    return name.endswith((".tar.gz", ".tgz", ".tar.xz", ".txz", ".tar.bz2", ".tbz2", ".tar"))


def measure_artifact_size(
    artifact: str | pathlib.Path,
    *,
    unpacked_dir: str | pathlib.Path | None = None,
    top_n: int = 10,
) -> dict[str, Any]:
    path = pathlib.Path(artifact)
    if not path.exists():
        raise FileNotFoundError(f"Artifact not found: {path}")

    compressed_bytes: int | None
    if path.is_dir():
        compressed_bytes = None
        unpacked_bytes, entry_count, entries = inspect_directory_size(path)
    else:
        compressed_bytes = path.stat().st_size
        if unpacked_dir is not None:
            upath = pathlib.Path(unpacked_dir)
            if not upath.is_dir():
                raise FileNotFoundError(f"Unpacked directory not found: {upath}")
            unpacked_bytes, entry_count, entries = inspect_directory_size(upath)
        elif zipfile.is_zipfile(path):
            unpacked_bytes, entry_count, entries = inspect_zip_size(path)
        elif _is_tar_path(path):
            unpacked_bytes, entry_count, entries = inspect_tar_size(path)
        else:
            unpacked_bytes = compressed_bytes
            entry_count = 1
            entries = [(path.name, compressed_bytes)]

    entries.sort(key=lambda item: (-item[1], item[0]))
    top_entries = [{"path": p, "bytes": b} for p, b in entries[: max(0, top_n)]]
    return {
        "artifact": str(path),
        "artifact_name": path.name,
        "artifact_exists": True,
        "compressed_bytes": compressed_bytes,
        "unpacked_bytes": unpacked_bytes,
        "entry_count": entry_count,
        "top_entries": top_entries,
    }


def evaluate_size_budget(
    platform: str,
    artifact: str | pathlib.Path,
    budget_data: dict[str, Any],
    *,
    unpacked_dir: str | pathlib.Path | None = None,
    top_n: int = 10,
    fail_on_missing_budget: bool = False,
) -> dict[str, Any]:
    errors: list[str] = []
    platforms = budget_data.get("platforms", {})
    platform_cfg = platforms.get(platform)
    if not isinstance(platform_cfg, dict):
        errors.append(f"Platform '{platform}' not defined in budget file")
        return {
            "schema_version": SCHEMA_VERSION,
            "mode": "size",
            "platform": platform,
            "artifact": str(artifact),
            "artifact_exists": False,
            "compressed_bytes": None,
            "unpacked_bytes": None,
            "entry_count": 0,
            "top_entries": [],
            "checks": [],
            "passed": False,
            "errors": errors,
        }

    size_cfg = platform_cfg.get("size", {})
    if not isinstance(size_cfg, dict):
        size_cfg = {}

    try:
        measured = measure_artifact_size(artifact, unpacked_dir=unpacked_dir, top_n=top_n)
    except (FileNotFoundError, OSError, zipfile.BadZipFile, tarfile.TarError, ValueError) as exc:
        errors.append(str(exc))
        return {
            "schema_version": SCHEMA_VERSION,
            "mode": "size",
            "platform": platform,
            "artifact": str(artifact),
            "artifact_exists": False,
            "compressed_bytes": None,
            "unpacked_bytes": None,
            "entry_count": 0,
            "top_entries": [],
            "checks": [],
            "passed": False,
            "errors": errors,
        }

    checks: list[CheckResult] = [
        compare_metric(
            "compressed_bytes",
            measured["compressed_bytes"],
            size_cfg.get("compressed_bytes_max"),
            "bytes",
            fail_on_missing_budget=fail_on_missing_budget,
        ),
        compare_metric(
            "unpacked_bytes",
            measured["unpacked_bytes"],
            size_cfg.get("unpacked_bytes_max"),
            "bytes",
            fail_on_missing_budget=fail_on_missing_budget,
        ),
    ]

    passed = (not errors) and all(c.status != "fail" for c in checks)
    return {
        "schema_version": SCHEMA_VERSION,
        "mode": "size",
        "platform": platform,
        **measured,
        "budgets": {
            "compressed_bytes_max": size_cfg.get("compressed_bytes_max"),
            "unpacked_bytes_max": size_cfg.get("unpacked_bytes_max"),
        },
        "checks": [asdict(c) for c in checks],
        "passed": passed,
        "errors": errors,
    }


# ---------------------------------------------------------------------------
# Process tree & OS-native metric parsers (pure, unit-testable offline)
# ---------------------------------------------------------------------------


def parse_byte_value(raw: str) -> int | None:
    """Parse byte strings like '1982848 B', '1936 KB', '123.4M', '45.2 GiB'."""
    text = raw.strip()
    m = re.match(r"^([0-9]+(?:\.[0-9]+)?)\s*([A-Za-z]*)$", text)
    if not m:
        return None
    val = float(m.group(1))
    unit = m.group(2).lower() or "b"
    mult = _BYTE_UNITS.get(unit)
    if mult is None:
        return None
    return int(round(val * mult))


def build_process_tree(parent_map: dict[int, int], root_pids: list[int]) -> list[int]:
    """Return sorted unique PIDs for all root_pids and their descendants."""
    children: dict[int, list[int]] = {}
    for pid, ppid in parent_map.items():
        if pid == ppid:
            continue
        children.setdefault(ppid, []).append(pid)

    visited: set[int] = set()
    stack = list(root_pids)
    while stack:
        current = stack.pop()
        if current in visited:
            continue
        visited.add(current)
        for child in children.get(current, ()):
            if child not in visited:
                stack.append(child)
    return sorted(visited)


def aggregate_tree_memory_bytes(per_pid_bytes: dict[int, int], tree_pids: list[int]) -> int:
    return sum(per_pid_bytes.get(pid, 0) for pid in tree_pids)


def aggregate_tree_cpu_pct(per_pid_cpu: dict[int, float], tree_pids: list[int]) -> float:
    return round(sum(per_pid_cpu.get(pid, 0.0) for pid in tree_pids), 3)


def parse_ps_ppid_table(text: str) -> dict[int, int]:
    """Parse output of `ps -axo pid=,ppid=` into {pid: ppid}."""
    mapping: dict[int, int] = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) < 2:
            continue
        try:
            pid = int(parts[0])
            ppid = int(parts[1])
        except ValueError:
            continue
        mapping[pid] = ppid
    return mapping


def parse_ps_cpu_table(text: str) -> dict[int, float]:
    """Parse output of `ps -p <pids> -o pid=,pcpu=` into {pid: cpu_pct}."""
    mapping: dict[int, float] = {}
    for line in text.splitlines():
        parts = line.split()
        if len(parts) < 2:
            continue
        try:
            pid = int(parts[0])
            cpu = float(parts[1].replace(",", "."))
        except ValueError:
            continue
        mapping[pid] = cpu
    return mapping


def parse_macos_footprint_bytes(text: str) -> int | None:
    """Parse macOS physical footprint from `footprint -f bytes` or `vmmap -summary`."""
    patterns = (
        re.compile(r"Footprint:\s*([0-9]+(?:\.[0-9]+)?\s*[A-Za-z]+)", re.IGNORECASE),
        re.compile(r"Physical footprint:\s*([0-9]+(?:\.[0-9]+)?\s*[A-Za-z]+)", re.IGNORECASE),
        re.compile(r"phys_footprint:\s*([0-9]+(?:\.[0-9]+)?\s*[A-Za-z]*)", re.IGNORECASE),
    )
    for pat in patterns:
        m = pat.search(text)
        if m:
            parsed = parse_byte_value(m.group(1))
            if parsed is not None:
                return parsed
    return None


def parse_linux_proc_stat(text: str) -> tuple[int, int, int, int] | None:
    """Parse `/proc/<pid>/stat` into (pid, ppid, utime_ticks, stime_ticks).

    Safely handles process comm names containing spaces or parentheses.
    """
    stripped = text.strip()
    if not stripped:
        return None
    rparen = stripped.rfind(")")
    lparen = stripped.find("(")
    if lparen == -1 or rparen == -1 or rparen < lparen:
        return None
    try:
        pid = int(stripped[:lparen].strip())
    except ValueError:
        return None
    rest = stripped[rparen + 1 :].split()
    # After comm: [0]=state, [1]=ppid, ..., [11]=utime, [12]=stime
    if len(rest) < 13:
        return None
    try:
        ppid = int(rest[1])
        utime = int(rest[11])
        stime = int(rest[12])
    except ValueError:
        return None
    return pid, ppid, utime, stime


def parse_linux_smaps_pss_bytes(text: str) -> int | None:
    """Parse PSS from `/proc/<pid>/smaps_rollup` or full `/proc/<pid>/smaps` (in bytes)."""
    total_kb = 0
    found = False
    for line in text.splitlines():
        m = re.match(r"^Pss:\s*([0-9]+)\s*kB\s*$", line.strip(), re.IGNORECASE)
        if m:
            total_kb += int(m.group(1))
            found = True
    if not found:
        return None
    return total_kb * KIB


def parse_windows_process_json(text: str) -> list[dict[str, Any]]:
    """Parse PowerShell `ConvertTo-Json` process snapshot (single object or list)."""
    raw = text.strip()
    if not raw:
        return []
    parsed = json.loads(raw)
    items = [parsed] if isinstance(parsed, dict) else parsed
    if not isinstance(items, list):
        raise ValueError("Windows process JSON must be an object or array")
    normalized: list[dict[str, Any]] = []
    for item in items:
        if not isinstance(item, dict):
            continue
        pid_raw = item.get("ProcessId", item.get("IDProcess"))
        if pid_raw is None:
            continue
        ppid_raw = item.get("ParentProcessId", item.get("CreatingProcessID", 0))
        ws_private_raw = item.get("WorkingSetPrivate", 0)
        cpu_raw = item.get("PercentProcessorTime", 0.0)
        normalized.append(
            {
                "pid": int(pid_raw),
                "ppid": int(ppid_raw or 0),
                "name": str(item.get("Name", "")),
                "private_working_set_bytes": int(ws_private_raw or 0),
                "cpu_pct": float(cpu_raw or 0.0),
            }
        )
    return normalized


def format_win_sampling_ps_script(
    process_name: str | None = None,
    root_pid: int | None = None,
) -> str:
    """Build a PowerShell snippet emitting process tree JSON with Private Working Set and CPU%."""
    root_expr = "@()"
    if root_pid is not None:
        root_expr = f"@({int(root_pid)})"
    elif process_name:
        safe = process_name.replace("'", "''")
        if safe.lower().endswith(".exe"):
            safe = safe[:-4]
        root_expr = f"@($procs | Where-Object {{ $_.Name -eq '{safe}' -or $_.Name -eq '{safe}.exe' }} | Select-Object -ExpandProperty ProcessId)"

    return (
        "$procs = @(Get-CimInstance Win32_Process | Select-Object ProcessId,ParentProcessId,Name); "
        "$perf = @{}; "
        "Get-CimInstance Win32_PerfFormattedData_PerfProc_Process | ForEach-Object { "
        "$perf[[int]$_.IDProcess] = $_ }; "
        f"$roots = {root_expr}; "
        "$rows = foreach ($p in $procs) { "
        "$id = [int]$p.ProcessId; "
        "$pf = $perf[$id]; "
        "[PSCustomObject]@{ "
        "ProcessId = $id; "
        "ParentProcessId = [int]$p.ParentProcessId; "
        "Name = [string]$p.Name; "
        "WorkingSetPrivate = if ($pf) { [int64]$pf.WorkingSetPrivate } else { [int64]0 }; "
        "PercentProcessorTime = if ($pf) { [double]$pf.PercentProcessorTime } else { [double]0 } "
        "} }; "
        "@{ roots = $roots; processes = @($rows) } | ConvertTo-Json -Depth 4 -Compress"
    )


# ---------------------------------------------------------------------------
# Live process sampling (macOS, Linux, Windows via local PowerShell or SSH)
# ---------------------------------------------------------------------------


def _sample_macos_tree(root_pids: list[int]) -> dict[str, Any]:
    ps_ppid = subprocess.run(
        ["ps", "-axo", "pid=,ppid="],
        capture_output=True,
        text=True,
        check=False,
    )
    parent_map = parse_ps_ppid_table(ps_ppid.stdout)
    alive_roots = [pid for pid in root_pids if pid in parent_map]
    if not alive_roots:
        return {"pids": [], "memory_bytes": 0, "cpu_pct": 0.0, "memory_metric": "physical_footprint"}
    tree_pids = build_process_tree(parent_map, alive_roots)

    pid_arg = ",".join(str(p) for p in tree_pids)
    ps_cpu = subprocess.run(
        ["ps", "-p", pid_arg, "-o", "pid=,pcpu="],
        capture_output=True,
        text=True,
        check=False,
    )
    cpu_map = parse_ps_cpu_table(ps_cpu.stdout)

    mem_map: dict[int, int] = {}
    for pid in tree_pids:
        fp = subprocess.run(
            ["footprint", "-f", "bytes", "-p", str(pid)],
            capture_output=True,
            text=True,
            check=False,
        )
        val = parse_macos_footprint_bytes(fp.stdout)
        if val is None:
            vm = subprocess.run(
                ["vmmap", "-summary", str(pid)],
                capture_output=True,
                text=True,
                check=False,
            )
            val = parse_macos_footprint_bytes(vm.stdout)
        if val is not None:
            mem_map[pid] = val

    return {
        "pids": tree_pids,
        "memory_bytes": aggregate_tree_memory_bytes(mem_map, tree_pids),
        "cpu_pct": aggregate_tree_cpu_pct(cpu_map, tree_pids),
        "memory_metric": "physical_footprint",
    }


def _read_linux_proc_snapshot() -> tuple[dict[int, int], dict[int, int]]:
    parent_map: dict[int, int] = {}
    ticks_map: dict[int, int] = {}
    proc_root = pathlib.Path("/proc")
    if not proc_root.is_dir():
        return parent_map, ticks_map
    for entry in proc_root.iterdir():
        if not entry.name.isdigit():
            continue
        stat_path = entry / "stat"
        try:
            parsed = parse_linux_proc_stat(stat_path.read_text(encoding="utf-8", errors="replace"))
        except OSError:
            continue
        if parsed is None:
            continue
        pid, ppid, utime, stime = parsed
        parent_map[pid] = ppid
        ticks_map[pid] = utime + stime
    return parent_map, ticks_map


def _sample_linux_tree(
    root_pids: list[int],
    prev_ticks: dict[int, int] | None = None,
    elapsed_s: float = 0.0,
) -> tuple[dict[str, Any], dict[int, int]]:
    parent_map, ticks_map = _read_linux_proc_snapshot()
    alive_roots = [pid for pid in root_pids if pid in parent_map]
    if not alive_roots:
        return (
            {"pids": [], "memory_bytes": 0, "cpu_pct": 0.0, "memory_metric": "pss"},
            ticks_map,
        )
    tree_pids = build_process_tree(parent_map, alive_roots)

    mem_map: dict[int, int] = {}
    for pid in tree_pids:
        pss: int | None = None
        for rel in ("smaps_rollup", "smaps"):
            smaps_path = pathlib.Path("/proc") / str(pid) / rel
            try:
                content = smaps_path.read_text(encoding="utf-8", errors="replace")
            except OSError:
                continue
            pss = parse_linux_smaps_pss_bytes(content)
            if pss is not None:
                break
        if pss is not None:
            mem_map[pid] = pss

    cpu_map: dict[int, float] = {}
    if prev_ticks is not None and elapsed_s > 0.0:
        hz = float(os.sysconf("SC_CLK_TCK"))
        for pid in tree_pids:
            if pid in prev_ticks and pid in ticks_map:
                dt = max(0, ticks_map[pid] - prev_ticks[pid])
                cpu_map[pid] = (dt / hz) / elapsed_s * 100.0

    return (
        {
            "pids": tree_pids,
            "memory_bytes": aggregate_tree_memory_bytes(mem_map, tree_pids),
            "cpu_pct": aggregate_tree_cpu_pct(cpu_map, tree_pids),
            "memory_metric": "pss",
        },
        ticks_map,
    )


def _sample_windows_ps(
    *,
    process_name: str | None = None,
    root_pid: int | None = None,
    ssh_runner: Callable[[str], subprocess.CompletedProcess[str]] | None = None,
) -> dict[str, Any]:
    ps = format_win_sampling_ps_script(process_name=process_name, root_pid=root_pid)
    enc = base64.b64encode(ps.encode("utf-16le")).decode("ascii")
    if ssh_runner is not None:
        res = ssh_runner(f"powershell -NoProfile -EncodedCommand {enc}")
    else:
        res = subprocess.run(
            ["powershell", "-NoProfile", "-EncodedCommand", enc],
            capture_output=True,
            text=True,
            encoding="utf-8",
            errors="replace",
            check=False,
        )
    if res.returncode != 0:
        raise RuntimeError(f"Windows sampling failed (rc={res.returncode}): {res.stderr.strip()}")
    payload = json.loads(res.stdout.strip())
    roots_raw = payload.get("roots", [])
    if isinstance(roots_raw, int):
        roots = [roots_raw]
    else:
        roots = [int(r) for r in (roots_raw or [])]
    procs = parse_windows_process_json(json.dumps(payload.get("processes", [])))
    parent_map = {p["pid"]: p["ppid"] for p in procs}
    if root_pid is not None and root_pid in parent_map and root_pid not in roots:
        roots.append(root_pid)
    tree_pids = build_process_tree(parent_map, roots)
    mem_map = {p["pid"]: p["private_working_set_bytes"] for p in procs}
    cpu_map = {p["pid"]: p["cpu_pct"] for p in procs}
    return {
        "pids": tree_pids,
        "memory_bytes": aggregate_tree_memory_bytes(mem_map, tree_pids),
        "cpu_pct": aggregate_tree_cpu_pct(cpu_map, tree_pids),
        "memory_metric": "private_working_set",
    }


def sample_process_tree(
    *,
    platform: str,
    root_pid: int | None = None,
    command: list[str] | None = None,
    win_host: str | None = None,
    process_name: str | None = None,
    duration_seconds: float = 5.0,
    interval_seconds: float = 1.0,
) -> dict[str, Any]:
    """Sample a live process tree and return aggregated memory/CPU metrics."""
    proc: subprocess.Popen[bytes] | None = None
    cold_start_ms: float | None = None
    started_at = time.monotonic()

    try:
        if command:
            proc = subprocess.Popen(command)
            root_pid = proc.pid
            cold_start_ms = round((time.monotonic() - started_at) * 1000.0, 2)

        samples: list[dict[str, Any]] = []
        prev_ticks: dict[int, int] | None = None
        last_t = time.monotonic()
        end_t = last_t + max(0.0, duration_seconds)

        ssh_runner: Callable[[str], subprocess.CompletedProcess[str]] | None = None
        if win_host:
            def _run(remote_cmd: str) -> subprocess.CompletedProcess[str]:
                return subprocess.run(
                    ["ssh", "-o", "BatchMode=yes", "-o", "ConnectTimeout=10", win_host, remote_cmd],
                    capture_output=True,
                    text=True,
                    encoding="utf-8",
                    errors="replace",
                    timeout=60,
                    check=False,
                )
            ssh_runner = _run

        while True:
            now = time.monotonic()
            elapsed = now - last_t
            last_t = now
            if win_host or platform == "windows-x64":
                snap = _sample_windows_ps(
                    process_name=process_name,
                    root_pid=root_pid,
                    ssh_runner=ssh_runner,
                )
            elif sys.platform == "darwin":
                if root_pid is None:
                    raise ValueError("--pid or --command is required on macOS")
                snap = _sample_macos_tree([root_pid])
            elif sys.platform.startswith("linux"):
                if root_pid is None:
                    raise ValueError("--pid or --command is required on Linux")
                snap, prev_ticks = _sample_linux_tree([root_pid], prev_ticks=prev_ticks, elapsed_s=elapsed)
            else:
                raise RuntimeError(f"Unsupported sampling host platform: {sys.platform}")

            snap["elapsed_s"] = round(now - started_at, 3)
            samples.append(snap)

            if time.monotonic() >= end_t:
                break
            time.sleep(max(0.05, interval_seconds))

        mem_values_mb = [s["memory_bytes"] / MIB for s in samples if s["pids"]]
        cpu_values = [s["cpu_pct"] for s in samples if s["pids"]]
        # Drop the very first Linux delta sample when computing average CPU if multiple exist.
        if sys.platform.startswith("linux") and not win_host and len(cpu_values) > 1:
            cpu_values = cpu_values[1:]

        return {
            "memory_metric": PLATFORM_MEMORY_METRICS.get(platform, "unknown"),
            "spawn_to_pid_ms": cold_start_ms,
            "sample_count": len(samples),
            "memory_mb_median": round(compute_median(mem_values_mb), 3) if mem_values_mb else None,
            "memory_mb_max": round(max(mem_values_mb), 3) if mem_values_mb else None,
            "cpu_pct_avg": round(sum(cpu_values) / len(cpu_values), 3) if cpu_values else None,
            "samples": samples,
        }
    finally:
        if proc is not None and proc.poll() is None:
            proc.terminate()
            try:
                proc.wait(timeout=5)
            except subprocess.TimeoutExpired:
                proc.kill()
                proc.wait(timeout=5)


# ---------------------------------------------------------------------------
# Runtime budget evaluation
# ---------------------------------------------------------------------------


def aggregate_runtime_runs(payload: dict[str, Any]) -> tuple[dict[str, float | None], dict[str, Any]]:
    """Extract per-metric medians from either a single-run dict or {'runs': [...]}."""
    runs_raw = payload.get("runs")
    if isinstance(runs_raw, list) and runs_raw:
        runs = [r for r in runs_raw if isinstance(r, dict)]
    else:
        runs = [payload]

    aggregated: dict[str, float | None] = {}
    stats: dict[str, Any] = {}
    for metric_key, _budget_key, _unit in RUNTIME_BUDGET_KEYS:
        vals: list[float] = []
        for run in runs:
            v = run.get(metric_key)
            if isinstance(v, (int, float)) and not isinstance(v, bool):
                vals.append(float(v))
        if vals:
            med = compute_median(vals)
            aggregated[metric_key] = round(med, 3) if med is not None else None
            stats[metric_key] = {
                "run_count": len(vals),
                "min": round(min(vals), 3),
                "median": aggregated[metric_key],
                "max": round(max(vals), 3),
            }
        else:
            aggregated[metric_key] = None
    return aggregated, stats


def evaluate_runtime_budget(
    platform: str,
    metrics_payload: dict[str, Any],
    budget_data: dict[str, Any],
    *,
    fail_on_missing_budget: bool = False,
) -> dict[str, Any]:
    errors: list[str] = []
    platforms = budget_data.get("platforms", {})
    platform_cfg = platforms.get(platform)
    if not isinstance(platform_cfg, dict):
        errors.append(f"Platform '{platform}' not defined in budget file")
        return {
            "schema_version": SCHEMA_VERSION,
            "mode": "runtime",
            "platform": platform,
            "metrics": {},
            "stats": {},
            "checks": [],
            "passed": False,
            "errors": errors,
        }

    runtime_cfg = platform_cfg.get("runtime", {})
    if not isinstance(runtime_cfg, dict):
        runtime_cfg = {}

    aggregated, stats = aggregate_runtime_runs(metrics_payload)
    checks: list[CheckResult] = []
    for metric_key, budget_key, unit in RUNTIME_BUDGET_KEYS:
        checks.append(
            compare_metric(
                metric_key,
                aggregated.get(metric_key),
                runtime_cfg.get(budget_key),
                unit,
                fail_on_missing_budget=fail_on_missing_budget,
            )
        )

    metadata = {
        k: metrics_payload[k]
        for k in ("commit", "os", "hardware", "notes")
        if k in metrics_payload
    }
    passed = (not errors) and all(c.status != "fail" for c in checks)
    return {
        "schema_version": SCHEMA_VERSION,
        "mode": "runtime",
        "platform": platform,
        "memory_metric": runtime_cfg.get("memory_metric", PLATFORM_MEMORY_METRICS.get(platform)),
        "metadata": metadata,
        "metrics": aggregated,
        "stats": stats,
        "checks": [asdict(c) for c in checks],
        "passed": passed,
        "errors": errors,
    }


def _map_sample_to_metrics(
    sample_result: dict[str, Any],
    scenario: str,
    window_state: str,
) -> dict[str, Any]:
    metrics: dict[str, Any] = {}
    if sample_result.get("memory_mb_median") is not None:
        if scenario == "idle":
            metrics["idle_memory_mb"] = sample_result["memory_mb_median"]
        elif scenario == "voice_5p":
            metrics["voice_5p_memory_mb"] = sample_result["memory_mb_median"]
        elif scenario == "voice_5p_60m":
            metrics["voice_5p_60m_memory_mb"] = sample_result["memory_mb_median"]
    if sample_result.get("cpu_pct_avg") is not None and scenario in ("voice_5p", "voice_5p_60m"):
        if window_state == "minimized":
            metrics["voice_5p_cpu_minimized_pct"] = sample_result["cpu_pct_avg"]
        else:
            metrics["voice_5p_cpu_visible_pct"] = sample_result["cpu_pct_avg"]
    return metrics


# ---------------------------------------------------------------------------
# CLI
# ---------------------------------------------------------------------------


def _emit_report(report: dict[str, Any], output_path: str | None) -> None:
    encoded = json.dumps(report, indent=2)
    if output_path:
        out = pathlib.Path(output_path)
        out.parent.mkdir(parents=True, exist_ok=True)
        out.write_text(encoded + "\n", encoding="utf-8")
    print(encoded)


def build_parser() -> argparse.ArgumentParser:
    parser = argparse.ArgumentParser(
        description="Mumbo desktop client resource benchmarks and package size budget checker."
    )
    sub = parser.add_subparsers(dest="mode", required=True)

    size_p = sub.add_parser(
        "size",
        help="Measure compressed and unpacked package sizes and check against budgets.",
    )
    size_p.add_argument("--platform", required=True, choices=SUPPORTED_PLATFORMS)
    size_p.add_argument("--artifact", required=True, help="Path to packaged archive, binary, or directory.")
    size_p.add_argument("--unpacked-dir", help="Optional pre-extracted directory to measure unpacked size.")
    size_p.add_argument("--budget-file", default=DEFAULT_BUDGET_FILE, help="Path to perf_budgets.json.")
    size_p.add_argument("--top", type=int, default=10, help="Number of largest unpacked entries to include.")
    size_p.add_argument(
        "--fail-on-missing-budget",
        action="store_true",
        help="Fail when a size budget entry is null/unset.",
    )
    size_p.add_argument("--output", help="Optional path to write JSON report.")

    rt_p = sub.add_parser(
        "runtime",
        help="Sample live process-tree metrics or evaluate a recorded metrics JSON file against budgets.",
    )
    rt_p.add_argument("--platform", required=True, choices=SUPPORTED_PLATFORMS)
    rt_p.add_argument("--budget-file", default=DEFAULT_BUDGET_FILE, help="Path to perf_budgets.json.")
    rt_p.add_argument("--metrics-json", help="Path to recorded runtime metrics JSON (single run or {'runs': [...]}).")
    rt_p.add_argument("--pid", type=int, help="Root PID of a running client to sample.")
    rt_p.add_argument("--process-name", help="Process name for Windows sampling (local or via --win-host).")
    rt_p.add_argument("--win-host", help="SSH destination for remote Windows sampling.")
    rt_p.add_argument(
        "--scenario",
        choices=("cold_start", "idle", "voice_5p", "voice_5p_60m"),
        default="voice_5p",
        help="Scenario label used to map sampled metrics to budget keys.",
    )
    rt_p.add_argument(
        "--window-state",
        choices=("visible", "minimized"),
        default="visible",
        help="Window visibility state used for CPU budget mapping.",
    )
    rt_p.add_argument("--duration-seconds", type=float, default=5.0, help="Live sampling duration in seconds.")
    rt_p.add_argument("--interval-seconds", type=float, default=1.0, help="Live sampling interval in seconds.")
    rt_p.add_argument(
        "--fail-on-missing-budget",
        action="store_true",
        help="Fail when a runtime budget entry is null/unset.",
    )
    rt_p.add_argument("--output", help="Optional path to write JSON report.")
    rt_p.add_argument(
        "--command",
        nargs=argparse.REMAINDER,
        help="Command to launch and sample (must appear last).",
    )
    return parser


def main(argv: list[str] | None = None) -> int:
    parser = build_parser()
    args = parser.parse_args(argv)

    try:
        budget_data = load_budget_file(args.budget_file)
    except (FileNotFoundError, OSError, json.JSONDecodeError, ValueError) as exc:
        _emit_report(
            {
                "schema_version": SCHEMA_VERSION,
                "mode": args.mode,
                "platform": args.platform,
                "passed": False,
                "errors": [str(exc)],
            },
            args.output,
        )
        return 1

    if args.mode == "size":
        report = evaluate_size_budget(
            args.platform,
            args.artifact,
            budget_data,
            unpacked_dir=args.unpacked_dir,
            top_n=args.top,
            fail_on_missing_budget=args.fail_on_missing_budget,
        )
        _emit_report(report, args.output)
        return 0 if report["passed"] else 1

    # runtime mode
    if args.metrics_json:
        mpath = pathlib.Path(args.metrics_json)
        if not mpath.is_file():
            _emit_report(
                {
                    "schema_version": SCHEMA_VERSION,
                    "mode": "runtime",
                    "platform": args.platform,
                    "passed": False,
                    "errors": [f"Metrics file not found: {mpath}"],
                },
                args.output,
            )
            return 1
        try:
            payload = json.loads(mpath.read_text(encoding="utf-8"))
        except (OSError, json.JSONDecodeError) as exc:
            _emit_report(
                {
                    "schema_version": SCHEMA_VERSION,
                    "mode": "runtime",
                    "platform": args.platform,
                    "passed": False,
                    "errors": [str(exc)],
                },
                args.output,
            )
            return 1
        report = evaluate_runtime_budget(
            args.platform,
            payload,
            budget_data,
            fail_on_missing_budget=args.fail_on_missing_budget,
        )
        _emit_report(report, args.output)
        return 0 if report["passed"] else 1

    if not any((args.pid, args.command, args.process_name, args.win_host)):
        _emit_report(
            {
                "schema_version": SCHEMA_VERSION,
                "mode": "runtime",
                "platform": args.platform,
                "passed": False,
                "errors": ["Specify --metrics-json, --pid, --process-name, --win-host, or --command."],
            },
            args.output,
        )
        return 1

    try:
        sample = sample_process_tree(
            platform=args.platform,
            root_pid=args.pid,
            command=args.command,
            win_host=args.win_host,
            process_name=args.process_name,
            duration_seconds=args.duration_seconds,
            interval_seconds=args.interval_seconds,
        )
    except (OSError, RuntimeError, ValueError, json.JSONDecodeError) as exc:
        _emit_report(
            {
                "schema_version": SCHEMA_VERSION,
                "mode": "runtime",
                "platform": args.platform,
                "passed": False,
                "errors": [str(exc)],
            },
            args.output,
        )
        return 1

    mapped = _map_sample_to_metrics(sample, args.scenario, args.window_state)
    report = evaluate_runtime_budget(
        args.platform,
        mapped,
        budget_data,
        fail_on_missing_budget=args.fail_on_missing_budget,
    )
    report["sampling"] = sample
    report["scenario"] = args.scenario
    report["window_state"] = args.window_state
    _emit_report(report, args.output)
    return 0 if report["passed"] else 1


if __name__ == "__main__":
    sys.exit(main())
