# Real-User QA Release Testing Runbook

Before sharing a rolling preview or release build with human testers, run the **7-Gate Real-User Release Gate** in addition to unit tests and MCP contract suites. Both scripts use Python 3 stdlib only, bypass local HTTP proxies (`ProxyHandler({})`), and accept all hosts, URLs, credentials, and artifact paths via CLI flags.

> **Security Rule:** Never hardcode or commit private LAN IP addresses, hostnames, usernames, SSH targets, or bearer tokens into scripts, tests, docs, Issues, or PRs.

## The 7-Gate Release Gate

| Gate | Tier | Tool | What It Verifies |
|---|---|---|---|
| **1. Launch (macOS)** | Tier A | `scripts/qa_real_user_gate.py` | Launches packaged `Mumbo.app` for 4s, asserts no early exit (`dyld`, `Fatal error:`, `SIGTRAP`), sends `SIGTERM`, and fails if the process group does not exit cleanly within `3.0s` (reaping with `SIGKILL` only on failure). |
| **2. Real-Time Channel Sync** | Tier A | `scripts/qa_real_user_gate.py` | Opens `GET /api/v1/events` (`text/event-stream`), waits for `: connected`, creates and deletes a throwaway channel through the admin API (cleaned up in `finally`; needs `--admin-url` and `--admin-token` or `MUMBO_ADMIN_BOOTSTRAP_TOKEN`), and asserts `channel_created` and `channel_deleted` arrive within 3s. |
| **3. Presence Reconciliation** | Tier A | `scripts/qa_real_user_gate.py` | Checks `GET /readyz` (`livekit`, `redis`, `persistence`) and validates `GET /api/v1/presence` JSON schema. |
| **4. Remote Audio Playback** | Tier A | `scripts/qa_real_user_gate.py` | Performs a comment-stripped audit of `core/crates/mumbo-voice/src/livekit_adapter.rs` (`RoomEvent::TrackSubscribed`, `RoomEvent::TrackUnsubscribed`, and a remote playback sink such as `NativeAudioStream`), and optionally checks live `AUDIO`/`MICROPHONE` tracks via LiveKit Twirp `ListParticipants`. |
| **5. LiveKit SFU Ready** | Tier A | `scripts/qa_real_user_gate.py` | Mints an HMAC-SHA256 admin JWT (`roomAdmin`, `roomList`) and verifies `POST /twirp/livekit.RoomService/ListRooms`. |
| **6. Daily-Use Smoke Journey** | Tier A | `scripts/qa_real_user_gate.py` | Exercises `GET /api/v1/server` (skips cleanly if `allow_local_accounts` is `false`), registers two ephemeral users (`local_register`), rotates user A's refresh token, mints join tokens, uploads/downloads a synthetic 1x1 PNG attachment, posts/fetches a channel message and DM round-trip, and cleans up tombstones, logouts, and optional admin `PATCH` deactivation in `finally` with redacted output. Opt out with `--skip-daily-smoke`. |
| **7. OTA Manifest Completeness** | Tier A | `scripts/qa_real_user_gate.py` | When `--manifest <path>` is passed (skips otherwise), reuses `scripts/generate_update_manifest.py` `validate_manifest` for schema v1, checks `--require-platforms`, cross-checks downloadable artifacts against `--sha256sums`, and optionally verifies artifact URL reachability via `--check-manifest-urls` (`HEAD` with `GET Range: bytes=0-0` fallback only on HTTP `405`). |
| **Linux Runtime Compat** | Tier B | `scripts/qa_real_user_gate.py` | Optional `--linux-tarball` check inspecting ELF64 `GLIBC_x.y` requirements inside `libmumbo_voice.so`, `libmumbo_core.so`, and `mumbo-linux`. Shared libraries enforce required and weak `<= GLIBC_2.35` (Ubuntu 22.04 LTS); `mumbo-linux` enforces required `<= GLIBC_2.35` (currently `GLIBC_2.34`) and caps optional `VER_FLG_WEAK` references (such as `pidfd_spawnp`/`pidfd_getpid@GLIBC_2.39` from Rust `std::process::Command` linked on Ubuntu 24.04) at `<= GLIBC_2.39`. The GTK 4.12 / libadwaita 1.4 GUI binary still targets Ubuntu 24.04+. |

### Tier Policy

- **Tier A (`Launch (macOS)`, `Real-Time Channel Sync`, `Presence Reconciliation`, `Remote Audio Playback`, `LiveKit SFU Ready`, `Daily-Use Smoke Journey`, `OTA Manifest Completeness`):** Release blockers. Any Tier A failure prints `VERDICT: BLOCKED (DO NOT HAND TO HUMANS)` and exits with status `1`.
- **Tier B (`Linux Runtime Compat`):** Compatibility warning/report. Reported in the scorecard without flipping a passing Tier A verdict to blocked.

### Additional CLI Flags

- `--skip-daily-smoke`: Skip Gate 6 (`Daily-Use Smoke Journey`).
- `--manifest <path>`: Path to `update-manifest.json` to enable Gate 7 (`OTA Manifest Completeness`).
- `--sha256sums <path>`: Optional `SHA256SUMS` file cross-checked against downloadable manifest entries (`filename` + `sha256`).
- `--require-platforms <csv>`: Optional comma-separated list of required platforms (for example, `macos,windows,linux,android,web`).
- `--check-manifest-urls`: Optional flag enabling public HTTPS `HEAD` reachability checks on manifest artifact URLs (proxy-bypassed, redirects not followed, rejects `localhost` and non-global literal/DNS-resolved IPs, falling back to `GET` with `Range: bytes=0-0` only on HTTP `405`, expecting `2xx`/`3xx`).

## Runnable Commands

### 1. Offline Unit Tests (CI / Local)

```bash
make test-real-user-gate
# Equivalent:
python3 -B -m unittest scripts/test_qa_real_user_gate.py -v
```

### 2. Core Real-User Release Gate (macOS / Linux)

Against a local dev stack (`http://127.0.0.1:8080` + `http://127.0.0.1:7880`):

```bash
python3 -B scripts/qa_real_user_gate.py \
  --server-url http://127.0.0.1:8080 \
  --livekit-url http://127.0.0.1:7880 \
  --skip-release-binaries
```

Against a staged preview server and release artifacts (including OTA manifest completeness):

```bash
python3 -B scripts/qa_real_user_gate.py \
  --server-url http://<SERVER_HOST>:8080 \
  --livekit-url http://<SERVER_HOST>:7880 \
  --livekit-key <LIVEKIT_API_KEY> \
  --livekit-secret <LIVEKIT_API_SECRET> \
  --macos-app /path/to/Mumbo.app \
  --linux-tarball /path/to/mumbo-linux-x64.tar.gz \
  --manifest /path/to/update-manifest.json \
  --sha256sums /path/to/SHA256SUMS \
  --require-platforms macos,windows,linux,android,web \
  --check-manifest-urls \
  --check-room mumbo-root
```

### 3. Remote Windows 2-Client Real-User Probe

Builds and runs a temporary `.NET 8` probe directly against the **shipped** Windows preview binaries (`Mumbo.Core.dll`, `mumbo_core.dll`, `mumbo_voice.dll`) with two live `MumboSessionStore` + `NativeVoiceTransport` instances:

- **W-U0:** Native backend health + executable presence + recent Windows Application EventLog crash count.
- **W-U1:** Real-time channel auto-sync (Client B sees Client A's new channel within 3s without manual refresh).
- **W-U2:** Direct channel switch (`JoinChannelAsync` without manual `LeaveChannelAsync`).
- **W-U3:** Mutual 2-user participant visibility (both clients see each other by identity).
- **W-M1:** LiveKit SFU Twirp `ListParticipants` confirms Client A is `ACTIVE` with a published `AUDIO`/`MICROPHONE` track in default `VoiceActivity` mode.

```bash
python3 -B scripts/qa_win_real_user.py \
  --win-host <WIN_SSH_TARGET> \
  --win-dir 'C:\path\to\extracted\Mumbo-preview' \
  --server-url http://<SERVER_HOST>:8080 \
  --livekit-url http://<SERVER_HOST>:7880 \
  --livekit-key <LIVEKIT_API_KEY> \
  --livekit-secret <LIVEKIT_API_SECRET>
```

Temporary probe directories on the remote host and throwaway sync channels on the server are cleaned up automatically in `finally`.

## Rolling-Release Checklist

1. Verify CI build artifacts and `SHA256SUMS` match the target commit SHA.
2. Run `make test-real-user-gate` locally.
3. Run `scripts/qa_real_user_gate.py` against the deployed preview server and staged macOS/Linux artifacts; require exit code `0` (`VERDICT: PASS (READY FOR HUMAN TESTING)`).
4. When validating Windows preview builds, run `scripts/qa_win_real_user.py` against the extracted release directory; require all 5 checks (`W-U0`, `W-U1`, `W-U2`, `W-U3`, `W-M1`) to pass.
5. Confirm no throwaway QA channels or stray client processes remain before handing builds to human testers.
