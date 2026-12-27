#!/usr/bin/env python3
"""Repeatable voice delay, packet loss, and room capacity benchmark harness.

Implements Issue #689 using Python stdlib only:
  - delay:    synthetic click/chirp generation and cross-correlation one-way
              audio delay estimation on a single clock.
  - loss:     isolated Linux network-namespace `tc netem` loss/delay matrix
              paired with WebRTC inbound-rtp concealed-audio stats parsing.
  - capacity: LiveKit CLI (`lk perf load-test`) room-scaling benchmark with
              SFU and `mumbo-server` CPU, memory, and egress sampling via
              `docker stats` (and optional Prometheus scrape).

Design invariants:
  - Never reports a pass when a required tool (`lk`, `tc`, `ip`, `docker`) or
    live dependency is missing: emits `status: "skipped"` or `"error"` and
    exits non-zero (2 for missing prerequisites/skips, 1 for runtime errors).
  - Never applies `tc netem` outside an isolated network namespace.
  - Never emits secrets (`LIVEKIT_API_SECRET`, tokens) in JSON reports or logs.
  - Mirrors Mumbo's Opus/RED/DTX/FEC publish settings from
    `core/crates/mumbo-voice/src/lib.rs` and `livekit_adapter.rs`.
"""

from __future__ import annotations

import argparse
import array
import cmath
import datetime as dt
import json
import math
import os
import platform
import re
import shlex
import shutil
import statistics
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
import wave
from dataclasses import asdict, dataclass
from pathlib import Path
from typing import Any, Callable, Mapping, Sequence

SCHEMA_VERSION = 1

# Publish-option constants mirrored from core/crates/mumbo-voice/src/lib.rs.
DEFAULT_SAMPLE_RATE_HZ = 48_000
MIN_OPUS_BITRATE_BPS = 12_000
MAX_OPUS_BITRATE_BPS = 510_000

DEFAULT_LOSS_MATRIX: tuple[tuple[float, int], ...] = (
    (0.0, 0),
    (5.0, 0),
    (15.0, 0),
    (30.0, 0),
    (0.0, 100),
)
DEFAULT_CAPACITY_SIZES: tuple[int, ...] = (10, 25, 50, 100)
DEFAULT_ACTIVE_SPEAKERS = 5

VIRTUAL_AUDIO_CAVEAT = (
    "Virtual audio paths exclude microphone and speaker hardware delay "
    "(ADC/DAC buffering, OS audio driver latency, and acoustic propagation)."
)

EXIT_OK = 0
EXIT_ERROR = 1
EXIT_SKIPPED = 2


@dataclass(frozen=True)
class AudioProfileSpec:
    """Mirrors `AudioProfilePreset` in `core/crates/mumbo-voice/src/lib.rs`."""

    name: str
    max_bitrate_bps: int
    stereo: bool
    dtx: bool
    red: bool
    in_band_fec: bool
    sample_rate_hz: int = DEFAULT_SAMPLE_RATE_HZ


AUDIO_PROFILES: dict[str, AudioProfileSpec] = {
    "voice": AudioProfileSpec(
        name="voice",
        max_bitrate_bps=128_000,
        stereo=False,
        dtx=True,
        red=True,
        in_band_fec=True,
    ),
    "low_bandwidth": AudioProfileSpec(
        name="low_bandwidth",
        max_bitrate_bps=12_000,
        stereo=False,
        dtx=True,
        red=True,
        in_band_fec=True,
    ),
    "music_hifi": AudioProfileSpec(
        name="music_hifi",
        max_bitrate_bps=256_000,
        stereo=True,
        dtx=False,
        red=True,
        in_band_fec=True,
    ),
}


def build_publish_options(
    profile_name: str = "voice",
    target_bitrate_bps: int | None = None,
) -> dict[str, Any]:
    """Resolve Mumbo `TrackPublishOptions` parity metadata for synthetic senders."""
    key = profile_name.strip().lower()
    if key not in AUDIO_PROFILES:
        valid = ", ".join(sorted(AUDIO_PROFILES))
        raise ValueError(f"unsupported audio profile {profile_name!r}; expected one of: {valid}")
    spec = AUDIO_PROFILES[key]
    clamped_default = max(MIN_OPUS_BITRATE_BPS, min(MAX_OPUS_BITRATE_BPS, spec.max_bitrate_bps))
    ceiling = MIN_OPUS_BITRATE_BPS if spec.name == "low_bandwidth" else MAX_OPUS_BITRATE_BPS
    if target_bitrate_bps is not None:
        max_bitrate = max(MIN_OPUS_BITRATE_BPS, min(MAX_OPUS_BITRATE_BPS, target_bitrate_bps))
        max_bitrate = min(max_bitrate, ceiling)
    else:
        max_bitrate = min(clamped_default, ceiling)
    return {
        "profile": spec.name,
        "codec": "opus",
        "max_bitrate_bps": max_bitrate,
        "dtx": spec.dtx,
        "red": spec.red,
        "in_band_fec": spec.in_band_fec,
        "channels": 2 if spec.stereo else 1,
        "sample_rate_hz": spec.sample_rate_hz,
        "source": "microphone",
    }


# ---------------------------------------------------------------------------
# Signal generation, WAV I/O, and cross-correlation delay estimation
# ---------------------------------------------------------------------------


def generate_chirp_signal(
    sample_rate: int = DEFAULT_SAMPLE_RATE_HZ,
    duration_s: float = 0.05,
    f0_hz: float = 300.0,
    f1_hz: float = 3400.0,
    amplitude: float = 0.8,
) -> list[float]:
    """Generate a Hann-windowed linear sine chirp for sharp cross-correlation."""
    if sample_rate <= 0:
        raise ValueError("sample_rate must be positive")
    n = max(1, int(round(sample_rate * duration_s)))
    if n == 1:
        return [amplitude]
    k = (f1_hz - f0_hz) / duration_s
    out: list[float] = []
    for i in range(n):
        t = i / sample_rate
        phase = 2.0 * math.pi * (f0_hz * t + 0.5 * k * t * t)
        window = 0.5 * (1.0 - math.cos(2.0 * math.pi * i / (n - 1)))
        out.append(amplitude * window * math.sin(phase))
    return out


def generate_click_signal(
    sample_rate: int = DEFAULT_SAMPLE_RATE_HZ,
    pulse_ms: float = 2.0,
    amplitude: float = 0.85,
) -> list[float]:
    """Generate a band-limited raised-cosine bipolar click pulse."""
    if sample_rate <= 0:
        raise ValueError("sample_rate must be positive")
    n = max(4, int(round(sample_rate * (pulse_ms / 1000.0))))
    out: list[float] = []
    for i in range(n):
        env = 0.5 * (1.0 - math.cos(2.0 * math.pi * i / (n - 1)))
        carrier = math.sin(2.0 * math.pi * 2.0 * i / (n - 1))
        out.append(amplitude * env * carrier)
    return out


def generate_probe_track(
    kind: str = "chirp",
    sample_rate: int = DEFAULT_SAMPLE_RATE_HZ,
    duration_s: float = 1.0,
    offset_ms: float = 50.0,
) -> tuple[list[float], list[float]]:
    """Build `(reference_pulse, full_track)` with a single probe at `offset_ms`."""
    if kind == "chirp":
        pulse = generate_chirp_signal(sample_rate=sample_rate)
    elif kind == "click":
        pulse = generate_click_signal(sample_rate=sample_rate)
    else:
        raise ValueError(f"unsupported probe kind {kind!r}; expected 'chirp' or 'click'")
    total_samples = max(len(pulse) + 1, int(round(sample_rate * duration_s)))
    offset_samples = int(round(sample_rate * (offset_ms / 1000.0)))
    if offset_samples < 0 or offset_samples + len(pulse) > total_samples:
        raise ValueError("offset_ms places probe outside track duration")
    track = [0.0] * total_samples
    for idx, sample in enumerate(pulse):
        track[offset_samples + idx] = sample
    return pulse, track


def write_wav_mono_s16(path: Path, samples: Sequence[float], sample_rate: int) -> None:
    """Write normalized mono float samples (`[-1, 1]`) as 16-bit PCM WAV."""
    pcm = array.array("h")
    for s in samples:
        clamped = max(-1.0, min(1.0, s))
        pcm.append(int(round(clamped * 32767.0)))
    if sys.byteorder != "little":
        pcm.byteswap()
    with wave.open(str(path), "wb") as wf:
        wf.setnchannels(1)
        wf.setsampwidth(2)
        wf.setframerate(sample_rate)
        wf.writeframes(pcm.tobytes())


def read_wav_mono_f32(path: Path) -> tuple[int, list[float]]:
    """Read a 16-bit PCM WAV file into mono normalized floats (`[-1, 1]`)."""
    with wave.open(str(path), "rb") as wf:
        channels = wf.getnchannels()
        sampwidth = wf.getsampwidth()
        sample_rate = wf.getframerate()
        raw = wf.readframes(wf.getnframes())
    if sampwidth != 2:
        raise ValueError(f"unsupported WAV sample width {sampwidth * 8}-bit; expected 16-bit PCM")
    pcm = array.array("h")
    pcm.frombytes(raw)
    if sys.byteorder != "little":
        pcm.byteswap()
    if channels == 1:
        return sample_rate, [v / 32768.0 for v in pcm]
    mono: list[float] = []
    for i in range(0, len(pcm), channels):
        frame = pcm[i : i + channels]
        mono.append((sum(frame) / len(frame)) / 32768.0)
    return sample_rate, mono


def _next_pow2(n: int) -> int:
    p = 1
    while p < n:
        p <<= 1
    return p


def _fft_inplace(buf: list[complex], inverse: bool = False) -> None:
    """Iterative radix-2 Cooley-Tukey FFT in pure Python."""
    n = len(buf)
    j = 0
    for i in range(1, n):
        bit = n >> 1
        while j & bit:
            j ^= bit
            bit >>= 1
        j ^= bit
        if i < j:
            buf[i], buf[j] = buf[j], buf[i]

    length = 2
    sign = 1.0 if inverse else -1.0
    while length <= n:
        angle = sign * 2.0 * math.pi / length
        wlen = cmath.rect(1.0, angle)
        half = length >> 1
        for i in range(0, n, length):
            w = 1.0 + 0.0j
            for k in range(half):
                u = buf[i + k]
                v = buf[i + k + half] * w
                buf[i + k] = u + v
                buf[i + k + half] = u - v
                w *= wlen
        length <<= 1

    if inverse:
        inv_n = 1.0 / n
        for i in range(n):
            buf[i] *= inv_n


def _direct_cross_correlate(
    reference: Sequence[float],
    recorded: Sequence[float],
    max_lag: int,
) -> list[float]:
    """Direct bounded linear cross-correlation for lags `0..max_lag`."""
    ref_len = len(reference)
    rec_len = len(recorded)
    limit = min(max_lag, rec_len - ref_len)
    if limit < 0:
        raise ValueError("recorded signal is shorter than reference signal")
    scores: list[float] = []
    for lag in range(limit + 1):
        acc = 0.0
        for i in range(ref_len):
            acc += reference[i] * recorded[lag + i]
        scores.append(acc)
    return scores


def estimate_delay_ms(
    reference: Sequence[float],
    recorded: Sequence[float],
    sample_rate: int = DEFAULT_SAMPLE_RATE_HZ,
    max_delay_ms: float | None = None,
    min_correlation: float = 0.15,
) -> dict[str, Any]:
    """Estimate positive one-way delay between `reference` and `recorded`.

    Uses FFT-accelerated normalized cross-correlation when signals are large
    enough to benefit, falling back to exact direct correlation for tiny arrays.
    """
    if sample_rate <= 0:
        raise ValueError("sample_rate must be positive")
    if not reference or not recorded:
        raise ValueError("reference and recorded signals must be non-empty")
    if len(recorded) < len(reference):
        raise ValueError("recorded signal must be at least as long as reference")

    ref_energy = sum(x * x for x in reference)
    if ref_energy <= 1e-12:
        raise ValueError("reference signal has zero energy")

    max_possible_lag = len(recorded) - len(reference)
    if max_delay_ms is None:
        max_lag = max_possible_lag
    else:
        max_lag = max(0, min(max_possible_lag, int(round(sample_rate * (max_delay_ms / 1000.0)))))

    # FFT cross-correlation: corr[lag] = sum_i recorded[lag + i] * reference[i]
    # Note: reversing reference yields linear convolution == cross-correlation.
    if len(reference) * (max_lag + 1) <= 250_000:
        corr = _direct_cross_correlate(reference, recorded, max_lag)
    else:
        n_fft = _next_pow2(len(recorded) + len(reference) - 1)
        fa = [0.0j] * n_fft
        fb = [0.0j] * n_fft
        for i, v in enumerate(recorded):
            fa[i] = complex(v, 0.0)
        ref_len = len(reference)
        for i, v in enumerate(reference):
            fb[ref_len - 1 - i] = complex(v, 0.0)
        _fft_inplace(fa, inverse=False)
        _fft_inplace(fb, inverse=False)
        prod = [fa[i] * fb[i] for i in range(n_fft)]
        _fft_inplace(prod, inverse=True)
        offset = ref_len - 1
        corr = [prod[offset + lag].real for lag in range(max_lag + 1)]

    # Compute sliding window energy of recorded signal for normalized NCC.
    prefix_sq = [0.0] * (len(recorded) + 1)
    for i, v in enumerate(recorded):
        prefix_sq[i + 1] = prefix_sq[i] + v * v

    ref_len = len(reference)
    best_lag = 0
    best_ncc = -1.0
    best_raw = corr[0]
    noise_sq_sum = 0.0
    noise_count = 0

    for lag, raw_val in enumerate(corr):
        rec_energy = prefix_sq[lag + ref_len] - prefix_sq[lag]
        denom = math.sqrt(ref_energy * rec_energy) if rec_energy > 1e-12 else 0.0
        ncc = (raw_val / denom) if denom > 1e-12 else 0.0
        if ncc > best_ncc:
            best_ncc = ncc
            best_lag = lag
            best_raw = raw_val

    # Estimate background correlation RMS outside the main lobe (+/- ref_len/4).
    guard = max(4, ref_len // 4)
    for lag, raw_val in enumerate(corr):
        if abs(lag - best_lag) > guard:
            rec_energy = prefix_sq[lag + ref_len] - prefix_sq[lag]
            denom = math.sqrt(ref_energy * rec_energy) if rec_energy > 1e-12 else 0.0
            ncc = (raw_val / denom) if denom > 1e-12 else 0.0
            noise_sq_sum += ncc * ncc
            noise_count += 1

    noise_rms = math.sqrt(noise_sq_sum / noise_count) if noise_count > 0 else 0.0
    if noise_rms > 1e-9 and best_ncc > 0:
        snr_db = 20.0 * math.log10(best_ncc / noise_rms)
    else:
        snr_db = None

    delay_ms = (best_lag / sample_rate) * 1000.0
    return {
        "delay_ms": round(delay_ms, 4),
        "lag_samples": best_lag,
        "peak_correlation": round(best_ncc, 6),
        "raw_peak": round(best_raw, 6),
        "snr_db": round(snr_db, 2) if snr_db is not None else None,
        "valid": best_ncc >= min_correlation,
    }


def percentile(values: Sequence[float], pct: float) -> float:
    """Linear-interpolated percentile in `[0, 100]`."""
    if not values:
        raise ValueError("cannot compute percentile of empty sequence")
    ordered = sorted(values)
    if len(ordered) == 1:
        return float(ordered[0])
    pos = (max(0.0, min(100.0, pct)) / 100.0) * (len(ordered) - 1)
    lo = int(math.floor(pos))
    hi = int(math.ceil(pos))
    if lo == hi:
        return float(ordered[lo])
    frac = pos - lo
    return float(ordered[lo] + (ordered[hi] - ordered[lo]) * frac)


def summarize_delays_ms(samples: Sequence[float]) -> dict[str, Any]:
    """Return count, min, median, p95, max, and mean delay statistics."""
    if not samples:
        raise ValueError("delay sample list must be non-empty")
    return {
        "count": len(samples),
        "min_ms": round(min(samples), 3),
        "median_ms": round(statistics.median(samples), 3),
        "p95_ms": round(percentile(samples, 95.0), 3),
        "max_ms": round(max(samples), 3),
        "mean_ms": round(statistics.fmean(samples), 3),
    }


# ---------------------------------------------------------------------------
# WebRTC receiver stats & concealed-audio parsing
# ---------------------------------------------------------------------------


def _stat_get(entry: Mapping[str, Any], camel: str, snake: str, default: Any = None) -> Any:
    if camel in entry:
        return entry[camel]
    if snake in entry:
        return entry[snake]
    return default


def _to_int(val: Any, default: int = 0) -> int:
    if val is None or isinstance(val, bool):
        return default
    try:
        return int(val)
    except (TypeError, ValueError):
        return default


def _to_float(val: Any, default: float = 0.0) -> float:
    if val is None or isinstance(val, bool):
        return default
    try:
        return float(val)
    except (TypeError, ValueError):
        return default


def parse_webrtc_inbound_audio_stats(payload: Any) -> dict[str, Any]:
    """Parse WebRTC `inbound-rtp` audio stats and compute concealed-audio share.

    Accepts a raw list of RTCStats dicts, a dict keyed by stat IDs (W3C
    `RTCStatsReport` JSON), or a wrapper dict containing `"stats"` or
    `"inbound_audio"`. Supports both camelCase and snake_case keys.
    """
    candidates: list[Mapping[str, Any]] = []
    if isinstance(payload, list):
        candidates = [item for item in payload if isinstance(item, Mapping)]
    elif isinstance(payload, Mapping):
        if isinstance(payload.get("stats"), list):
            candidates = [item for item in payload["stats"] if isinstance(item, Mapping)]
        elif isinstance(payload.get("inbound_audio"), list):
            candidates = [item for item in payload["inbound_audio"] if isinstance(item, Mapping)]
        elif _stat_get(payload, "type", "type") == "inbound-rtp":
            candidates = [payload]
        else:
            candidates = [v for v in payload.values() if isinstance(v, Mapping)]
    else:
        raise ValueError("unsupported WebRTC stats payload type")

    inbound_audio = []
    for entry in candidates:
        stat_type = str(_stat_get(entry, "type", "type", "")).lower()
        kind = str(_stat_get(entry, "kind", "media_type", "") or entry.get("mediaType", "")).lower()
        if stat_type in ("inbound-rtp", "inbound_rtp", "") and kind == "audio":
            inbound_audio.append(entry)

    if not inbound_audio:
        raise ValueError("no inbound-rtp audio entries found in WebRTC stats payload")

    total_samples = 0
    concealed_samples = 0
    silent_concealed_samples = 0
    concealment_events = 0
    packets_received = 0
    packets_lost = 0
    bytes_received = 0
    jitter_values_s: list[float] = []
    jb_delay_s = 0.0
    jb_emitted = 0

    for entry in inbound_audio:
        total_samples += max(0, _to_int(_stat_get(entry, "totalSamplesReceived", "total_samples_received")))
        concealed_samples += max(0, _to_int(_stat_get(entry, "concealedSamples", "concealed_samples")))
        silent_concealed_samples += max(
            0, _to_int(_stat_get(entry, "silentConcealedSamples", "silent_concealed_samples"))
        )
        concealment_events += max(0, _to_int(_stat_get(entry, "concealmentEvents", "concealment_events")))
        packets_received += max(0, _to_int(_stat_get(entry, "packetsReceived", "packets_received")))
        packets_lost += max(0, _to_int(_stat_get(entry, "packetsLost", "packets_lost")))
        bytes_received += max(0, _to_int(_stat_get(entry, "bytesReceived", "bytes_received")))
        jitter = _stat_get(entry, "jitter", "jitter")
        if jitter is not None:
            jitter_values_s.append(max(0.0, _to_float(jitter)))
        jb_delay_s += max(0.0, _to_float(_stat_get(entry, "jitterBufferDelay", "jitter_buffer_delay")))
        jb_emitted += max(0, _to_int(_stat_get(entry, "jitterBufferEmittedCount", "jitter_buffer_emitted_count")))

    active_concealed = max(0, concealed_samples - silent_concealed_samples)
    total_packets = packets_received + packets_lost

    concealed_ratio = (
        min(1.0, concealed_samples / total_samples) if total_samples > 0 else None
    )
    active_concealed_ratio = (
        min(1.0, active_concealed / total_samples) if total_samples > 0 else None
    )
    packet_loss_ratio = (packets_lost / total_packets) if total_packets > 0 else None
    avg_jitter_ms = (statistics.fmean(jitter_values_s) * 1000.0) if jitter_values_s else None
    avg_jb_delay_ms = ((jb_delay_s / jb_emitted) * 1000.0) if jb_emitted > 0 else None

    return {
        "streams": len(inbound_audio),
        "total_samples_received": total_samples,
        "concealed_samples": concealed_samples,
        "silent_concealed_samples": silent_concealed_samples,
        "active_concealed_samples": active_concealed,
        "concealment_events": concealment_events,
        "concealed_sample_ratio": round(concealed_ratio, 6) if concealed_ratio is not None else None,
        "concealed_pct": round(concealed_ratio * 100.0, 3) if concealed_ratio is not None else None,
        "active_concealed_sample_ratio": (
            round(active_concealed_ratio, 6) if active_concealed_ratio is not None else None
        ),
        "active_concealed_pct": (
            round(active_concealed_ratio * 100.0, 3) if active_concealed_ratio is not None else None
        ),
        "packets_received": packets_received,
        "packets_lost": packets_lost,
        "packet_loss_pct": (
            round(packet_loss_ratio * 100.0, 3) if packet_loss_ratio is not None else None
        ),
        "bytes_received": bytes_received,
        "jitter_ms": round(avg_jitter_ms, 3) if avg_jitter_ms is not None else None,
        "jitter_buffer_delay_ms": round(avg_jb_delay_ms, 3) if avg_jb_delay_ms is not None else None,
    }


def compute_inbound_audio_delta(
    before: Mapping[str, Any],
    after: Mapping[str, Any],
) -> dict[str, Any]:
    """Compute counter delta between two parsed `inbound-rtp` audio snapshots."""
    fields = (
        "total_samples_received",
        "concealed_samples",
        "silent_concealed_samples",
        "active_concealed_samples",
        "concealment_events",
        "packets_received",
        "packets_lost",
        "bytes_received",
    )
    delta: dict[str, int] = {}
    for field in fields:
        diff = _to_int(after.get(field)) - _to_int(before.get(field))
        if diff < 0:
            raise ValueError(f"negative counter delta for {field}: {diff} (counter reset?)")
        delta[field] = diff

    total_samples = delta["total_samples_received"]
    total_packets = delta["packets_received"] + delta["packets_lost"]
    concealed_ratio = (
        min(1.0, delta["concealed_samples"] / total_samples) if total_samples > 0 else None
    )
    active_ratio = (
        min(1.0, delta["active_concealed_samples"] / total_samples) if total_samples > 0 else None
    )
    loss_ratio = (delta["packets_lost"] / total_packets) if total_packets > 0 else None
    return {
        **delta,
        "concealed_sample_ratio": round(concealed_ratio, 6) if concealed_ratio is not None else None,
        "concealed_pct": round(concealed_ratio * 100.0, 3) if concealed_ratio is not None else None,
        "active_concealed_sample_ratio": round(active_ratio, 6) if active_ratio is not None else None,
        "active_concealed_pct": round(active_ratio * 100.0, 3) if active_ratio is not None else None,
        "packet_loss_pct": round(loss_ratio * 100.0, 3) if loss_ratio is not None else None,
        "jitter_ms": after.get("jitter_ms"),
        "jitter_buffer_delay_ms": after.get("jitter_buffer_delay_ms"),
    }


# ---------------------------------------------------------------------------
# Docker stats, Prometheus metrics, and `lk perf load-test` output parsing
# ---------------------------------------------------------------------------

_SIZE_UNITS: dict[str, float] = {
    "B": 1.0,
    "KB": 1e3,
    "MB": 1e6,
    "GB": 1e9,
    "TB": 1e12,
    "KIB": 1024.0,
    "MIB": 1024.0**2,
    "GIB": 1024.0**3,
    "TIB": 1024.0**4,
}


def parse_byte_size(raw: str) -> float:
    """Parse a human-readable size string like `'128.5MiB'` or `'45.6MB'` to bytes."""
    m = re.match(r"^\s*([0-9]+(?:\.[0-9]+)?)\s*([A-Za-z]+)\s*$", raw.strip())
    if not m:
        raise ValueError(f"unable to parse byte size: {raw!r}")
    value = float(m.group(1))
    unit = m.group(2).upper()
    if unit not in _SIZE_UNITS:
        raise ValueError(f"unknown byte unit {unit!r} in {raw!r}")
    return value * _SIZE_UNITS[unit]


def parse_docker_stats_line(line: str) -> dict[str, Any]:
    """Parse one JSON line from `docker stats --no-stream --format '{{json .}}'`."""
    data = json.loads(line)
    cpu_raw = str(data.get("CPUPerc", "0%")).strip().rstrip("%")
    cpu_pct = float(cpu_raw) if cpu_raw else 0.0

    mem_usage_raw = str(data.get("MemUsage", "0B / 0B"))
    mem_used_part, _, mem_limit_part = mem_usage_raw.partition("/")
    mem_used_mib = parse_byte_size(mem_used_part) / (1024.0**2)
    mem_limit_mib = parse_byte_size(mem_limit_part) / (1024.0**2) if mem_limit_part.strip() else 0.0

    net_io_raw = str(data.get("NetIO", "0B / 0B"))
    net_rx_part, _, net_tx_part = net_io_raw.partition("/")
    net_rx_bytes = parse_byte_size(net_rx_part)
    net_tx_bytes = parse_byte_size(net_tx_part) if net_tx_part.strip() else 0.0

    return {
        "name": str(data.get("Name", "")),
        "id": str(data.get("ID", "")),
        "cpu_pct": round(cpu_pct, 2),
        "mem_used_mib": round(mem_used_mib, 2),
        "mem_limit_mib": round(mem_limit_mib, 2),
        "net_rx_bytes": int(round(net_rx_bytes)),
        "net_tx_bytes": int(round(net_tx_bytes)),
    }


def parse_prometheus_metrics(text: str) -> dict[str, float]:
    """Extract numeric Prometheus exposition metrics (unlabeled sum per metric)."""
    totals: dict[str, float] = {}
    for line in text.splitlines():
        stripped = line.strip()
        if not stripped or stripped.startswith("#"):
            continue
        parts = stripped.split()
        if len(parts) < 2:
            continue
        metric_name = parts[0].split("{", 1)[0]
        try:
            value = float(parts[-1])
        except ValueError:
            continue
        totals[metric_name] = totals.get(metric_name, 0.0) + value
    return totals


def parse_lk_load_test_output(output: str) -> dict[str, Any]:
    """Parse summary indicators from `lk perf load-test` stdout/stderr."""
    errors = [
        line.strip()
        for line in output.splitlines()
        if re.search(r"\b(error|failed|fatal|panic)\b", line, re.IGNORECASE)
    ]
    summary_lines = [
        line.strip()
        for line in output.splitlines()
        if re.search(r"(summary|total|published|subscribed|bytes|bitrate|dropped|latency)", line, re.IGNORECASE)
    ]
    return {
        "line_count": len(output.splitlines()),
        "error_lines": errors[:20],
        "summary_lines": summary_lines[-20:],
        "has_errors": bool(errors),
    }


# ---------------------------------------------------------------------------
# Environment, tool detection, and tc netem command builders
# ---------------------------------------------------------------------------


def build_netem_commands(
    netns: str,
    iface: str,
    loss_pct: float,
    delay_ms: int,
) -> list[list[str]]:
    """Build isolated-netns `tc qdisc` command; never touches host interfaces."""
    if not netns.strip():
        raise ValueError("netns must be non-empty to keep host network untouched")
    if not iface.strip():
        raise ValueError("iface must be non-empty")
    if loss_pct < 0.0 or loss_pct > 100.0:
        raise ValueError(f"loss_pct out of range [0, 100]: {loss_pct}")
    if delay_ms < 0:
        raise ValueError(f"delay_ms must be >= 0: {delay_ms}")

    cmd = ["ip", "netns", "exec", netns, "tc", "qdisc", "replace", "dev", iface, "root", "netem"]
    if delay_ms > 0:
        cmd.extend(["delay", f"{delay_ms}ms"])
    if loss_pct > 0:
        cmd.extend(["loss", "random", f"{loss_pct:g}%"])
    if delay_ms == 0 and loss_pct == 0:
        return [["ip", "netns", "exec", netns, "tc", "qdisc", "del", "dev", iface, "root"]]
    return [cmd]


def build_lk_load_test_cmd(
    room: str,
    duration: str,
    audio_publishers: int,
    subscribers: int,
    identity_prefix: str = "mumbo-bench",
    num_per_second: int = 5,
    simulate_speakers: bool = True,
) -> list[str]:
    """Build `lk perf load-test` argv without placing credentials on the CLI."""
    cmd = [
        "lk",
        "perf",
        "load-test",
        "--room",
        room,
        "--duration",
        duration,
        "--audio-publishers",
        str(audio_publishers),
        "--subscribers",
        str(subscribers),
        "--identity-prefix",
        identity_prefix,
        "--num-per-second",
        str(num_per_second),
        "--no-simulcast",
    ]
    if simulate_speakers:
        cmd.append("--simulate-speakers")
    return cmd


def _run_cmd(
    cmd: Sequence[str],
    timeout: float = 15.0,
    env: Mapping[str, str] | None = None,
) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        list(cmd),
        capture_output=True,
        text=True,
        timeout=timeout,
        env=dict(env) if env is not None else None,
        check=False,
    )


def detect_tool_versions(
    which: Callable[[str], str | None] = shutil.which,
    runner: Callable[..., subprocess.CompletedProcess[str]] = _run_cmd,
) -> dict[str, dict[str, Any]]:
    """Inspect availability and version strings for benchmark dependencies."""
    tools: dict[str, dict[str, Any]] = {
        "python3": {"available": True, "path": sys.executable, "version": platform.python_version()},
    }
    probes = {
        "lk": ["lk", "--version"],
        "docker": ["docker", "--version"],
        "tc": ["tc", "-V"],
        "ip": ["ip", "-V"],
    }
    for name, cmd in probes.items():
        path = which(name)
        if not path:
            tools[name] = {"available": False, "path": None, "version": None}
            continue
        version = None
        try:
            proc = runner(cmd, timeout=5.0)
            combined = (proc.stdout or proc.stderr).strip().splitlines()
            if combined:
                version = combined[0].strip()
        except (OSError, subprocess.SubprocessError):
            version = None
        tools[name] = {"available": True, "path": path, "version": version}
    return tools


def check_docker_daemon(runner: Callable[..., subprocess.CompletedProcess[str]] = _run_cmd) -> bool:
    try:
        return runner(["docker", "info"], timeout=5.0).returncode == 0
    except (OSError, subprocess.SubprocessError):
        return False


def collect_hardware_info() -> dict[str, Any]:
    cpu_model = platform.processor() or platform.machine()
    mem_gb = None
    try:
        if sys.platform == "darwin":
            brand = _run_cmd(["sysctl", "-n", "machdep.cpu.brand_string"], timeout=3.0)
            if brand.returncode == 0 and brand.stdout.strip():
                cpu_model = brand.stdout.strip()
            mem = _run_cmd(["sysctl", "-n", "hw.memsize"], timeout=3.0)
            if mem.returncode == 0 and mem.stdout.strip().isdigit():
                mem_gb = round(int(mem.stdout.strip()) / (1024.0**3), 1)
        elif sys.platform.startswith("linux"):
            cpuinfo = Path("/proc/cpuinfo").read_text(encoding="utf-8", errors="ignore")
            for line in cpuinfo.splitlines():
                if line.lower().startswith("model name"):
                    cpu_model = line.split(":", 1)[1].strip()
                    break
            meminfo = Path("/proc/meminfo").read_text(encoding="utf-8", errors="ignore")
            for line in meminfo.splitlines():
                if line.startswith("MemTotal:"):
                    kb = int(line.split()[1])
                    mem_gb = round(kb / (1024.0**2), 1)
                    break
    except (OSError, subprocess.SubprocessError, ValueError):
        pass
    return {
        "os": platform.system(),
        "os_release": platform.release(),
        "arch": platform.machine(),
        "cpu_model": cpu_model,
        "cpu_count": os.cpu_count(),
        "memory_gb": mem_gb,
    }


def collect_git_commit(runner: Callable[..., subprocess.CompletedProcess[str]] = _run_cmd) -> str:
    try:
        proc = runner(["git", "rev-parse", "--short", "HEAD"], timeout=5.0)
        if proc.returncode == 0 and proc.stdout.strip():
            return proc.stdout.strip()
    except (OSError, subprocess.SubprocessError):
        pass
    return "unknown"


def _skipped(reason: str, missing_tools: Sequence[str] = (), **extra: Any) -> dict[str, Any]:
    return {
        "status": "skipped",
        "passed": False,
        "reason": reason,
        "missing_tools": list(missing_tools),
        **extra,
    }


def _error(reason: str, **extra: Any) -> dict[str, Any]:
    return {
        "status": "error",
        "passed": False,
        "reason": reason,
        **extra,
    }


# ---------------------------------------------------------------------------
# Scenario runners
# ---------------------------------------------------------------------------


def parse_loss_matrix(raw: str | None) -> list[tuple[float, int]]:
    """Parse comma-separated `loss%:delay_ms` pairs (e.g. `'0:0,5:0,15:0,30:0,0:100'`)."""
    if not raw:
        return list(DEFAULT_LOSS_MATRIX)
    matrix: list[tuple[float, int]] = []
    for item in raw.split(","):
        token = item.strip()
        if not token:
            continue
        loss_s, sep, delay_s = token.partition(":")
        loss_pct = float(loss_s.strip())
        delay_ms = int(delay_s.strip()) if sep else 0
        if not (0.0 <= loss_pct <= 100.0) or delay_ms < 0:
            raise ValueError(f"invalid loss:delay pair {token!r}")
        matrix.append((loss_pct, delay_ms))
    if not matrix:
        raise ValueError("loss matrix cannot be empty")
    return matrix


def parse_capacity_sizes(raw: str | None) -> list[int]:
    if not raw:
        return list(DEFAULT_CAPACITY_SIZES)
    sizes = [int(part.strip()) for part in raw.split(",") if part.strip()]
    if not sizes or any(s <= 0 for s in sizes):
        raise ValueError(f"invalid capacity sizes: {raw!r}")
    return sizes


def run_delay_scenario(
    args: argparse.Namespace,
    tools: Mapping[str, Mapping[str, Any]],
    publish_options: Mapping[str, Any],
    runner: Callable[..., subprocess.CompletedProcess[str]] = _run_cmd,
    docker_up: bool | None = None,
) -> dict[str, Any]:
    """Run synthetic click/chirp one-way delay measurement via cross-correlation."""
    # Offline WAV analysis mode (single-clock capture already recorded).
    if args.reference_wav and args.recorded_wav:
        ref_sr, ref_samples = read_wav_mono_f32(Path(args.reference_wav))
        rec_sr, rec_samples = read_wav_mono_f32(Path(args.recorded_wav))
        if ref_sr != rec_sr:
            return _error(f"sample rate mismatch: reference={ref_sr} Hz, recorded={rec_sr} Hz")
        est = estimate_delay_ms(ref_samples, rec_samples, sample_rate=ref_sr, max_delay_ms=args.max_delay_ms)
        if not est["valid"]:
            return _error(
                f"cross-correlation peak too weak ({est['peak_correlation']})",
                measurement=est,
                caveat=VIRTUAL_AUDIO_CAVEAT,
            )
        return {
            "status": "ok",
            "passed": True,
            "mode": "wav_analysis",
            "probe_kind": args.probe_kind,
            "sample_rate_hz": ref_sr,
            "publish_options": dict(publish_options),
            "trials": [est],
            "summary": summarize_delays_ms([est["delay_ms"]]),
            "caveat": VIRTUAL_AUDIO_CAVEAT,
        }

    if bool(args.reference_wav) != bool(args.recorded_wav):
        return _error("both --reference-wav and --recorded-wav must be provided together")

    missing = [name for name in ("docker", "lk") if not tools.get(name, {}).get("available")]
    if missing:
        return _skipped(
            f"missing required tool(s) for live delay benchmark: {', '.join(missing)}",
            missing_tools=missing,
            caveat=VIRTUAL_AUDIO_CAVEAT,
        )

    is_docker_up = check_docker_daemon(runner) if docker_up is None else docker_up
    if not is_docker_up:
        return _skipped(
            "Docker daemon is not running; start Docker and the local LiveKit stack first",
            missing_tools=["docker-daemon"],
            caveat=VIRTUAL_AUDIO_CAVEAT,
        )

    if not args.delay_capture_cmd:
        return _skipped(
            "live single-clock audio capture hook (--delay-capture-cmd) not configured; "
            "pass --delay-capture-cmd '<cmd receiving {reference_wav} {recorded_wav} {url}>' "
            "or analyze recorded files via --reference-wav / --recorded-wav",
            missing_tools=["delay-capture-hook"],
            caveat=VIRTUAL_AUDIO_CAVEAT,
        )

    trials: list[dict[str, Any]] = []
    delays_ms: list[float] = []
    with tempfile.TemporaryDirectory(prefix="mumbo-voice-delay-") as tmpdir:
        tmp = Path(tmpdir)
        for trial_idx in range(args.trials):
            ref_path = tmp / f"ref_{trial_idx}.wav"
            rec_path = tmp / f"rec_{trial_idx}.wav"
            ref_pulse, ref_track = generate_probe_track(
                kind=args.probe_kind,
                sample_rate=publish_options["sample_rate_hz"],
                duration_s=1.0,
                offset_ms=50.0,
            )
            write_wav_mono_s16(ref_path, ref_track, publish_options["sample_rate_hz"])
            formatted = args.delay_capture_cmd.format(
                reference_wav=str(ref_path),
                recorded_wav=str(rec_path),
                url=args.url,
                room=f"{args.room_prefix}-delay-{trial_idx}",
            )
            env = _livekit_env(args)
            proc = runner(shlex.split(formatted), timeout=args.timeout_s, env=env)
            if proc.returncode != 0:
                return _error(
                    f"delay capture command failed on trial {trial_idx} (rc={proc.returncode})",
                    stderr_tail=(proc.stderr or "")[-400:],
                    caveat=VIRTUAL_AUDIO_CAVEAT,
                )
            if not rec_path.exists():
                return _error(
                    f"delay capture command did not write recorded WAV: {rec_path}",
                    caveat=VIRTUAL_AUDIO_CAVEAT,
                )
            rec_sr, rec_samples = read_wav_mono_f32(rec_path)
            if rec_sr != publish_options["sample_rate_hz"]:
                return _error(f"recorded sample rate {rec_sr} != expected {publish_options['sample_rate_hz']}")
            est = estimate_delay_ms(
                ref_pulse,
                rec_samples,
                sample_rate=rec_sr,
                max_delay_ms=args.max_delay_ms,
            )
            est["trial"] = trial_idx
            est["reference_offset_ms"] = 50.0
            est["one_way_delay_ms"] = round(est["delay_ms"] - 50.0, 4)
            trials.append(est)
            if est["valid"]:
                delays_ms.append(est["one_way_delay_ms"])

    if not delays_ms:
        return _error("no valid delay estimates collected across trials", trials=trials, caveat=VIRTUAL_AUDIO_CAVEAT)

    return {
        "status": "ok",
        "passed": True,
        "mode": "live_capture",
        "probe_kind": args.probe_kind,
        "sample_rate_hz": publish_options["sample_rate_hz"],
        "publish_options": dict(publish_options),
        "trials": trials,
        "summary": summarize_delays_ms(delays_ms),
        "caveat": VIRTUAL_AUDIO_CAVEAT,
    }


def run_loss_scenario(
    args: argparse.Namespace,
    tools: Mapping[str, Mapping[str, Any]],
    publish_options: Mapping[str, Any],
    runner: Callable[..., subprocess.CompletedProcess[str]] = _run_cmd,
) -> dict[str, Any]:
    """Run isolated-netns `tc netem` loss/delay matrix and parse concealed-audio stats."""
    matrix = parse_loss_matrix(args.loss_matrix)
    missing = [name for name in ("tc", "ip") if not tools.get(name, {}).get("available")]
    if missing:
        return _skipped(
            f"missing required Linux traffic-control tool(s): {', '.join(missing)} "
            "(run on Linux with iproute2 and an isolated network namespace)",
            missing_tools=missing,
            planned_matrix=[{"loss_pct": loss, "added_delay_ms": delay} for loss, delay in matrix],
            caveat=VIRTUAL_AUDIO_CAVEAT,
        )

    if not sys.platform.startswith("linux"):
        return _skipped(
            f"tc netem network namespaces require Linux (detected {platform.system()})",
            missing_tools=["linux-netns"],
            planned_matrix=[{"loss_pct": loss, "added_delay_ms": delay} for loss, delay in matrix],
            caveat=VIRTUAL_AUDIO_CAVEAT,
        )

    if not args.netns or not args.netns_iface:
        return _skipped(
            "isolated network namespace (--netns and --netns-iface) must be supplied; "
            "refusing to apply tc netem to the host network",
            missing_tools=["isolated-netns"],
            planned_matrix=[{"loss_pct": loss, "added_delay_ms": delay} for loss, delay in matrix],
            caveat=VIRTUAL_AUDIO_CAVEAT,
        )

    if not args.loss_stats_cmd:
        return _skipped(
            "receiver stats hook (--loss-stats-cmd) not configured; "
            "pass --loss-stats-cmd '<cmd printing WebRTC inbound-rtp stats JSON>'",
            missing_tools=["loss-stats-hook"],
            planned_matrix=[{"loss_pct": loss, "added_delay_ms": delay} for loss, delay in matrix],
            caveat=VIRTUAL_AUDIO_CAVEAT,
        )

    results: list[dict[str, Any]] = []
    env = _livekit_env(args)
    try:
        for loss_pct, delay_ms in matrix:
            cmds = build_netem_commands(args.netns, args.netns_iface, loss_pct, delay_ms)
            for cmd in cmds:
                proc = runner(cmd, timeout=15.0)
                if proc.returncode != 0 and not (loss_pct == 0 and delay_ms == 0):
                    return _error(
                        f"failed to configure tc netem ({loss_pct}% loss, {delay_ms}ms delay): "
                        f"{(proc.stderr or proc.stdout).strip()}",
                        results=results,
                        caveat=VIRTUAL_AUDIO_CAVEAT,
                    )
            formatted = args.loss_stats_cmd.format(
                loss_pct=loss_pct,
                delay_ms=delay_ms,
                netns=args.netns,
                url=args.url,
            )
            stats_proc = runner(shlex.split(formatted), timeout=args.timeout_s, env=env)
            if stats_proc.returncode != 0:
                return _error(
                    f"loss stats hook failed for {loss_pct}%/{delay_ms}ms (rc={stats_proc.returncode})",
                    stderr_tail=(stats_proc.stderr or "")[-400:],
                    results=results,
                    caveat=VIRTUAL_AUDIO_CAVEAT,
                )
            parsed = parse_webrtc_inbound_audio_stats(json.loads(stats_proc.stdout))
            results.append(
                {
                    "loss_pct": loss_pct,
                    "added_delay_ms": delay_ms,
                    "stats": parsed,
                }
            )
    finally:
        # Always attempt to clear netem rules inside the isolated namespace.
        cleanup_cmd = build_netem_commands(args.netns, args.netns_iface, 0.0, 0)[0]
        try:
            runner(cleanup_cmd, timeout=10.0)
        except (OSError, subprocess.SubprocessError):
            pass

    return {
        "status": "ok",
        "passed": True,
        "netns": args.netns,
        "iface": args.netns_iface,
        "publish_options": dict(publish_options),
        "results": results,
        "caveat": VIRTUAL_AUDIO_CAVEAT,
    }


def _livekit_env(args: argparse.Namespace) -> dict[str, str]:
    env = dict(os.environ)
    env["LIVEKIT_URL"] = args.url
    env["LIVEKIT_API_KEY"] = args.api_key
    env["LIVEKIT_API_SECRET"] = args.api_secret
    env["LIVEKIT_LEGACY_AUTH"] = "1"
    return env


def _sample_docker_containers(
    containers: Sequence[str],
    runner: Callable[..., subprocess.CompletedProcess[str]] = _run_cmd,
) -> dict[str, dict[str, Any]]:
    names = [c for c in containers if c]
    if not names:
        return {}
    cmd = ["docker", "stats", "--no-stream", "--format", "{{json .}}", *names]
    proc = runner(cmd, timeout=10.0)
    if proc.returncode != 0:
        return {}
    out: dict[str, dict[str, Any]] = {}
    for line in (proc.stdout or "").splitlines():
        line = line.strip()
        if not line:
            continue
        try:
            parsed = parse_docker_stats_line(line)
        except (ValueError, json.JSONDecodeError):
            continue
        if parsed["name"]:
            out[parsed["name"]] = parsed
    return out


def _scrape_prometheus(url: str, timeout: float = 3.0) -> dict[str, float] | None:
    try:
        with urllib.request.urlopen(url, timeout=timeout) as resp:
            body = resp.read().decode("utf-8", errors="ignore")
        return parse_prometheus_metrics(body)
    except (OSError, urllib.error.URLError, ValueError):
        return None


def _summarize_container_samples(
    samples: Sequence[dict[str, Any]],
    elapsed_s: float,
) -> dict[str, Any]:
    if not samples:
        return {"samples": 0}
    cpus = [s["cpu_pct"] for s in samples]
    mems = [s["mem_used_mib"] for s in samples]
    tx_delta = max(0, samples[-1]["net_tx_bytes"] - samples[0]["net_tx_bytes"])
    rx_delta = max(0, samples[-1]["net_rx_bytes"] - samples[0]["net_rx_bytes"])
    egress_mbps = ((tx_delta * 8.0) / elapsed_s / 1e6) if elapsed_s > 0 else 0.0
    ingress_mbps = ((rx_delta * 8.0) / elapsed_s / 1e6) if elapsed_s > 0 else 0.0
    return {
        "samples": len(samples),
        "cpu_pct_median": round(statistics.median(cpus), 2),
        "cpu_pct_peak": round(max(cpus), 2),
        "mem_mib_median": round(statistics.median(mems), 2),
        "mem_mib_peak": round(max(mems), 2),
        "egress_mbps": round(egress_mbps, 3),
        "ingress_mbps": round(ingress_mbps, 3),
    }


def run_capacity_scenario(
    args: argparse.Namespace,
    tools: Mapping[str, Mapping[str, Any]],
    publish_options: Mapping[str, Any],
    runner: Callable[..., subprocess.CompletedProcess[str]] = _run_cmd,
    docker_up: bool | None = None,
) -> dict[str, Any]:
    """Scale one voice room through 10/25/50/100 participants using `lk perf load-test`."""
    sizes = parse_capacity_sizes(args.capacity_sizes)
    missing = [name for name in ("lk", "docker") if not tools.get(name, {}).get("available")]
    if missing:
        return _skipped(
            f"missing required tool(s) for capacity benchmark: {', '.join(missing)}",
            missing_tools=missing,
            planned_sizes=sizes,
        )

    is_docker_up = check_docker_daemon(runner) if docker_up is None else docker_up
    if not is_docker_up:
        return _skipped(
            "Docker daemon is not running; start LiveKit (and optional mumbo-server) first",
            missing_tools=["docker-daemon"],
            planned_sizes=sizes,
        )

    # Confirm the target LiveKit container is running before launching load tests.
    containers = [args.livekit_container]
    if args.server_container:
        containers.append(args.server_container)
    probe_stats = _sample_docker_containers(containers, runner=runner)
    if args.livekit_container not in probe_stats:
        return _skipped(
            f"LiveKit container {args.livekit_container!r} is not running; start it with "
            "`docker compose -f deploy/docker-compose.dev.yml up -d redis livekit`",
            missing_tools=[f"container:{args.livekit_container}"],
            planned_sizes=sizes,
        )

    env = _livekit_env(args)
    tier_results: list[dict[str, Any]] = []
    for size in sizes:
        active_speakers = min(args.active_speakers, size)
        subscribers = max(0, size - active_speakers)
        room = f"{args.room_prefix}-cap-{size}"
        cmd = build_lk_load_test_cmd(
            room=room,
            duration=f"{args.duration_s}s",
            audio_publishers=active_speakers,
            subscribers=subscribers,
            simulate_speakers=True,
        )
        history: dict[str, list[dict[str, Any]]] = {c: [] for c in probe_stats}
        start_time = time.monotonic()
        before = _sample_docker_containers(list(probe_stats.keys()), runner=runner)
        for name, stat in before.items():
            history.setdefault(name, []).append(stat)

        proc = subprocess.Popen(
            cmd,
            stdout=subprocess.PIPE,
            stderr=subprocess.PIPE,
            text=True,
            env=env,
        )
        deadline = start_time + args.duration_s + 20.0
        while proc.poll() is None and time.monotonic() < deadline:
            time.sleep(min(2.0, max(0.5, args.sample_interval_s)))
            snap = _sample_docker_containers(list(probe_stats.keys()), runner=runner)
            for name, stat in snap.items():
                history.setdefault(name, []).append(stat)
        if proc.poll() is None:
            proc.terminate()
            try:
                stdout, stderr = proc.communicate(timeout=5.0)
            except subprocess.TimeoutExpired:
                proc.kill()
                stdout, stderr = proc.communicate()
        else:
            stdout, stderr = proc.communicate()
        elapsed_s = max(0.001, time.monotonic() - start_time)

        parsed_lk = parse_lk_load_test_output((stdout or "") + "\n" + (stderr or ""))
        prom = _scrape_prometheus(args.prometheus_url) if args.prometheus_url else None
        resources = {
            name: _summarize_container_samples(samples, elapsed_s)
            for name, samples in history.items()
        }
        tier_results.append(
            {
                "participants": size,
                "active_speakers": active_speakers,
                "subscribers": subscribers,
                "duration_s": round(elapsed_s, 2),
                "command": cmd,
                "returncode": proc.returncode,
                "lk_output": parsed_lk,
                "containers": resources,
                "prometheus": (
                    {
                        k: prom[k]
                        for k in (
                            "livekit_participant_total",
                            "livekit_room_total",
                            "livekit_packet_total",
                            "livekit_nack_total",
                        )
                        if k in prom
                    }
                    if prom
                    else None
                ),
            }
        )
        if proc.returncode != 0:
            return _error(
                f"lk perf load-test failed at {size} participants (rc={proc.returncode})",
                results=tier_results,
            )

    return {
        "status": "ok",
        "passed": True,
        "publish_options": dict(publish_options),
        "results": tier_results,
    }


def build_report(
    scenario_results: Mapping[str, Mapping[str, Any]],
    tools: Mapping[str, Mapping[str, Any]],
    publish_options: Mapping[str, Any],
    hardware: Mapping[str, Any] | None = None,
    git_commit: str | None = None,
) -> tuple[dict[str, Any], int]:
    """Assemble the benchmark JSON report and compute the strict exit code."""
    statuses = [res.get("status") for res in scenario_results.values()]
    if any(s == "error" for s in statuses):
        overall_status = "error"
        exit_code = EXIT_ERROR
    elif any(s == "skipped" for s in statuses) or not statuses:
        overall_status = "skipped"
        exit_code = EXIT_SKIPPED
    else:
        overall_status = "ok"
        exit_code = EXIT_OK

    report = {
        "schema_version": SCHEMA_VERSION,
        "timestamp_utc": dt.datetime.now(dt.timezone.utc).isoformat(),
        "git_commit": git_commit if git_commit is not None else collect_git_commit(),
        "hardware": dict(hardware) if hardware is not None else collect_hardware_info(),
        "tool_versions": dict(tools),
        "publish_options": dict(publish_options),
        "caveats": [VIRTUAL_AUDIO_CAVEAT],
        "overall_status": overall_status,
        "scenarios": {k: dict(v) for k, v in scenario_results.items()},
    }
    return report, exit_code


def build_arg_parser() -> argparse.ArgumentParser:
    p = argparse.ArgumentParser(
        description="Repeatable LiveKit voice delay, packet loss, and capacity benchmarks (Issue #689)."
    )
    p.add_argument(
        "--scenario",
        choices=("delay", "loss", "capacity", "all"),
        default="all",
        help="Benchmark scenario to run.",
    )
    p.add_argument(
        "--profile",
        choices=tuple(sorted(AUDIO_PROFILES)),
        default="voice",
        help="Mumbo AudioProfile publish preset to mirror.",
    )
    p.add_argument(
        "--target-bitrate-bps",
        type=int,
        default=None,
        help="Optional Opus target bitrate override (clamped to profile ceiling).",
    )
    p.add_argument(
        "--url",
        default=os.environ.get("LIVEKIT_URL", "http://localhost:7880"),
        help="LiveKit server URL (env: LIVEKIT_URL).",
    )
    p.add_argument(
        "--api-key",
        default=os.environ.get("LIVEKIT_API_KEY", "devkey"),
        help="LiveKit API key (env: LIVEKIT_API_KEY; never emitted in output).",
    )
    p.add_argument(
        "--api-secret",
        default=os.environ.get("LIVEKIT_API_SECRET", "secret"),
        help="LiveKit API secret (env: LIVEKIT_API_SECRET; never emitted in output).",
    )
    p.add_argument("--room-prefix", default="mumbo-bench", help="Room name prefix.")
    p.add_argument("--json", action="store_true", help="Emit JSON report to stdout.")
    p.add_argument("--output", type=Path, default=None, help="Write JSON report to this file.")
    p.add_argument("--timeout-s", type=float, default=60.0, help="Per-step hook timeout seconds.")

    # Delay options
    p.add_argument("--probe-kind", choices=("chirp", "click"), default="chirp")
    p.add_argument("--trials", type=int, default=5)
    p.add_argument("--max-delay-ms", type=float, default=1000.0)
    p.add_argument("--reference-wav", default=None, help="Offline analysis reference WAV path.")
    p.add_argument("--recorded-wav", default=None, help="Offline analysis recorded WAV path.")
    p.add_argument(
        "--delay-capture-cmd",
        default=None,
        help="Command template for live single-clock capture ({reference_wav} {recorded_wav} {url} {room}).",
    )

    # Loss options
    p.add_argument(
        "--loss-matrix",
        default="0:0,5:0,15:0,30:0,0:100",
        help="Comma-separated loss_pct:delay_ms pairs for tc netem.",
    )
    p.add_argument("--netns", default=None, help="Isolated Linux network namespace name.")
    p.add_argument("--netns-iface", default=None, help="Interface inside the isolated netns.")
    p.add_argument(
        "--loss-stats-cmd",
        default=None,
        help="Command template returning WebRTC inbound-rtp stats JSON ({loss_pct} {delay_ms} {netns} {url}).",
    )

    # Capacity options
    p.add_argument(
        "--capacity-sizes",
        default="10,25,50,100",
        help="Comma-separated room participant counts.",
    )
    p.add_argument("--active-speakers", type=int, default=DEFAULT_ACTIVE_SPEAKERS)
    p.add_argument("--duration-s", type=int, default=20, help="Load test duration per size.")
    p.add_argument("--sample-interval-s", type=float, default=2.0)
    p.add_argument("--livekit-container", default="mumbo-livekit")
    p.add_argument("--server-container", default="mumbo-server")
    p.add_argument("--prometheus-url", default=None, help="Optional LiveKit metrics URL (e.g. http://127.0.0.1:6789/metrics).")
    return p


def main(argv: Sequence[str] | None = None) -> int:
    parser = build_arg_parser()
    args = parser.parse_args(argv)
    publish_options = build_publish_options(args.profile, args.target_bitrate_bps)
    tools = detect_tool_versions()

    selected = ("delay", "loss", "capacity") if args.scenario == "all" else (args.scenario,)
    results: dict[str, dict[str, Any]] = {}
    for name in selected:
        if name == "delay":
            results[name] = run_delay_scenario(args, tools, publish_options)
        elif name == "loss":
            results[name] = run_loss_scenario(args, tools, publish_options)
        elif name == "capacity":
            results[name] = run_capacity_scenario(args, tools, publish_options)

    report, exit_code = build_report(results, tools, publish_options)
    encoded = json.dumps(report, indent=2, sort_keys=False)

    if args.output is not None:
        args.output.parent.mkdir(parents=True, exist_ok=True)
        args.output.write_text(encoded + "\n", encoding="utf-8")

    if args.json:
        print(encoded)
    else:
        print(f"voice_bench overall_status={report['overall_status']} commit={report['git_commit']}")
        for name, res in results.items():
            status = res.get("status", "unknown")
            reason = res.get("reason", "")
            line = f"  - {name}: {status}"
            if reason:
                line += f" ({reason})"
            print(line)
        print(f"note: {VIRTUAL_AUDIO_CAVEAT}")

    return exit_code


if __name__ == "__main__":
    raise SystemExit(main())
