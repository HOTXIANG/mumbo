# Voice Delay, Packet Loss, and Room Capacity Benchmarks

Repeatable benchmark harness for Mumbo's LiveKit voice path ([Issue #689](https://github.com/mumbo-org/mumbo/issues/689)).
The harness lives in [`scripts/voice_bench.py`](../scripts/voice_bench.py) (Python stdlib only), with offline unit tests in [`scripts/test_voice_bench.py`](../scripts/test_voice_bench.py) and an optional benchmark SFU config in [`deploy/livekit.bench.yaml`](../deploy/livekit.bench.yaml).

## Publish-Option Parity

Synthetic senders mirror the Opus/RED/DTX/FEC settings defined in `core/crates/mumbo-voice/src/lib.rs` and `core/crates/mumbo-voice/src/livekit_adapter.rs`:

| Profile | `max_bitrate_bps` | `channels` | `dtx` | `red` | `in_band_fec` | `sample_rate_hz` |
| --- | ---: | ---: | --- | --- | --- | ---: |
| `voice` (default) | `128000` | `1` (mono) | `true` | `true` | `true` | `48000` |
| `low_bandwidth` | `12000` | `1` (mono) | `true` | `true` | `true` | `48000` |
| `music_hifi` | `256000` | `2` (stereo) | `false` | `true` | `true` | `48000` |

## Method

### 1. Delay (`--scenario delay`)

- Generates a synthetic probe signal (`chirp`: Hann-windowed 300–3400 Hz linear sweep, or `click`: raised-cosine bipolar pulse) at 48 kHz mono 16-bit PCM.
- Runs publish/subscribe capture on a single clock via `--delay-capture-cmd` (placeholders: `{reference_wav}`, `{recorded_wav}`, `{url}`, `{room}`), or analyzes existing single-clock recordings offline via `--reference-wav` / `--recorded-wav`.
- Estimates one-way delay by normalized cross-correlation (FFT-accelerated for large signals, direct correlation for tiny arrays) and reports `min_ms`, `median_ms`, `p95_ms`, `max_ms`, `mean_ms`, `peak_correlation`, and `snr_db`.

### 2. Loss (`--scenario loss`)

- Default impairment matrix: `(0%, 0 ms)`, `(5%, 0 ms)`, `(15%, 0 ms)`, `(30%, 0 ms)`, and `(0%, 100 ms)`.
- Applies `tc netem` strictly inside an isolated Linux network namespace (`ip netns exec <ns> tc qdisc replace dev <iface> root netem ...`) and always attempts to delete the qdisc on exit. Refuses to touch host interfaces.
- Parses W3C WebRTC `inbound-rtp` audio receiver stats (both `camelCase` and `snake_case`) from `--loss-stats-cmd` and computes:
  - `concealed_sample_ratio` / `concealed_pct` = `concealedSamples / totalSamplesReceived`
  - `active_concealed_sample_ratio` / `active_concealed_pct` = `max(0, concealedSamples - silentConcealedSamples) / totalSamplesReceived` (separates loss PLC from DTX silence)
  - `concealment_events`, `packet_loss_pct`, `jitter_ms`, `jitter_buffer_delay_ms`.

### 3. Capacity (`--scenario capacity`)

- Scales one voice room through `10`, `25`, `50`, and `100` participants with 3–5 active speakers (default `5` audio publishers, remaining participants as subscribers) using `lk perf load-test --no-simulcast --simulate-speakers`.
- Passes `LIVEKIT_URL`, `LIVEKIT_API_KEY`, `LIVEKIT_API_SECRET`, and `LIVEKIT_LEGACY_AUTH=1` via subprocess environment variables only (never argv or JSON reports).
- Samples `docker stats --no-stream --format '{{json .}}'` for `mumbo-livekit` and `mumbo-server` to record median/peak CPU %, median/peak memory (MiB), and egress/ingress Mbps. Optionally scrapes `prometheus_port: 6789` when using `deploy/livekit.bench.yaml`.

### Local Stack & Benchmark Config

Standard local stack (`deploy/livekit.dev.yaml` allows up to 100 participants):

```bash
docker compose -f deploy/docker-compose.dev.yml up -d redis livekit
```

For headroom above 100 participants, a wider UDP range (`50000-50300`), and Prometheus metrics on `127.0.0.1:6789`, use `deploy/livekit.bench.yaml` separately (keeps dev defaults unchanged):

```bash
docker run --rm --name mumbo-livekit \
  -p 7880:7880 -p 7881:7881 -p 50000-50300:50000-50300/udp -p 127.0.0.1:6789:6789 \
  -v "$(pwd)/deploy/livekit.bench.yaml:/etc/livekit.yaml:ro" \
  livekit/livekit-server:v1.14.1 --config /etc/livekit.yaml --bind 0.0.0.0
```

## Commands

```bash
# Offline unit tests (no Docker, lk, or tc required)
python3 -m unittest discover -s scripts -p 'test_voice_bench.py' -v

# Live scenarios (missing tools or stopped containers exit 2; runtime errors exit 1)
python3 scripts/voice_bench.py --scenario delay --json
python3 scripts/voice_bench.py --scenario loss --json
python3 scripts/voice_bench.py --scenario capacity --json
```

### Exit Codes

- `0` (`overall_status: "ok"`): every requested scenario ran and passed.
- `1` (`overall_status: "error"`): at least one scenario failed at runtime.
- `2` (`overall_status: "skipped"`): at least one required tool (`lk`, `tc`, `ip`, `docker`), Linux netns, capture/stats hook, or running container was unavailable. Missing dependencies never report a pass.

## Caveats

- **Virtual audio paths exclude microphone and speaker hardware delay** (ADC/DAC buffering, OS audio driver latency, Bluetooth codecs, and acoustic propagation).
- Do not compare Mumbo numbers against Discord unless both products are measured with the exact same method, hardware, and network conditions.
- `tc netem` loss benchmarks require Linux with `iproute2` (`tc`, `ip`) and an isolated network namespace; macOS hosts will report `status: "skipped"` and exit `2`.

## Baseline Results

> No live-stack measurements are claimed yet. All live metrics below are explicitly **`unmeasured`** until executed against a running local stack (and Linux netns for `loss`).

### Capture Environment (Inspected)

| Field | Value |
| --- | --- |
| Commit | `e872654` |
| Hardware | Apple M5 Max, 18 cores, 48 GB RAM |
| OS | macOS 27.3.1 (arm64) |
| LiveKit CLI (`lk`) | `3.0.2` |
| LiveKit Server | `livekit/livekit-server:v1.14.1` (pinned in `deploy/docker-compose.dev.yml`; image not yet pulled locally) |
| `tc` / `ip` (iproute2) | Unavailable on macOS |
| Docker daemon | Running (no Mumbo containers started) |

### Delay

| Probe | Profile | Trials | Median (ms) | p95 (ms) | Min / Max (ms) | Status |
| --- | --- | ---: | ---: | ---: | ---: | --- |
| `chirp` | `voice` | — | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (no live capture hook / unpulled LiveKit image) |
| `click` | `voice` | — | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (no live capture hook / unpulled LiveKit image) |

### Packet Loss & Added Delay

| Random Loss | Added Delay | Concealed Share (%) | Active Concealed (%) | Packet Loss (%) | Jitter (ms) | Status |
| ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 0% | 0 ms | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (`tc`/`ip` unavailable on macOS) |
| 5% | 0 ms | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (`tc`/`ip` unavailable on macOS) |
| 15% | 0 ms | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (`tc`/`ip` unavailable on macOS) |
| 30% | 0 ms | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (`tc`/`ip` unavailable on macOS) |
| 0% | 100 ms | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (`tc`/`ip` unavailable on macOS) |

### Room Capacity

| Participants | Active Speakers | SFU CPU med/peak (%) | SFU Mem med/peak (MiB) | SFU Egress (Mbps) | `mumbo-server` CPU / Mem | Status |
| ---: | ---: | ---: | ---: | ---: | ---: | --- |
| 10 | 5 | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (`mumbo-livekit` container not running) |
| 25 | 5 | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (`mumbo-livekit` container not running) |
| 50 | 5 | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (`mumbo-livekit` container not running) |
| 100 | 5 | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | Skipped (`mumbo-livekit` container not running) |

## Pass-Threshold Framework

Because live-stack baselines are currently `unmeasured`, the table below defines the **framework and provisional formulas** to lock concrete pass thresholds immediately after recording the first baseline on reference hardware:

| Metric | Measurement Unit | Threshold Formula (post-baseline) | Notes |
| --- | --- | --- | --- |
| One-way delay (median) | ms | `<= baseline_median_ms * 1.20` (and absolute regression check) | Excludes mic/speaker hardware delay |
| One-way delay (p95) | ms | `<= baseline_p95_ms * 1.25` | Tracks jitter-buffer tail behavior |
| Concealed audio share @ 0% loss | % | `<= baseline_0pct + 0.5%` | Active PLC only (excludes DTX silence) |
| Concealed audio share @ 5% / 15% / 30% loss | % | `<= baseline_loss_pct + 2.0%` | Validates Opus RED + in-band FEC continuity |
| Concealed audio share @ 0% loss, +100 ms delay | % | `<= baseline_100ms_pct + 1.0%` | Checks steady-state jitter-buffer stability |
| SFU CPU peak @ 100 participants | % | `<= baseline_cpu_peak * 1.25` | Single-host comparison on matching CPU/OS |
| SFU memory peak @ 100 participants | MiB | `<= baseline_mem_peak * 1.25` | Detects leaks/buffering regressions |
| SFU egress @ 100 participants | Mbps | `<= baseline_egress_mbps * 1.20` | Verifies DTX / fanout efficiency |
| `mumbo-server` CPU & memory @ 100 participants | % / MiB | `<= baseline * 1.25` | Control-plane overhead must stay flat with audio load |
