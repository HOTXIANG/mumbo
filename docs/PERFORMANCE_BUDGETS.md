# Desktop Client Performance Budgets & Baselines

This document defines the repeatable measurement method, recorded baselines, and CI-enforced budgets for Mumbo's native desktop clients (`windows-x64`, `macos-arm64`, and `linux-x64`).

- Machine-readable budgets: [`scripts/perf_budgets.json`](../scripts/perf_budgets.json)
- Benchmark & checker CLI (Python 3 stdlib only): [`scripts/perf_budget.py`](../scripts/perf_budget.py)
- Offline unit tests: [`scripts/test_perf_budget.py`](../scripts/test_perf_budget.py)
- CI size enforcement: [`.github/workflows/rolling-preview.yml`](../.github/workflows/rolling-preview.yml)
- Tracking Issue: `#688` (related: `#699` Windows download size reduction)

> **External Context (Not Measured Here):** Public reporting on Discord mentions typical Electron usage under 1 GB and a screenshot of its in-development Rust client around 290 MB (conditions unspecified; source: Windows Latest, 2026-11-05). Mumbo treats **< 290 MiB Private Working Set** as the product target for Windows in a 5-person voice channel. None of Discord's numbers are recorded as Mumbo measurements below.

---

## 1. Units & Metric Definitions

- **Package sizes:** Reported in exact **bytes** and binary **MiB** (`1 MiB = 1,048,576 bytes`). Decimal **MB** (`1,000,000 bytes`) is noted where helpful for comparison with release downloads.
  - **Compressed size:** Exact archive size on disk (`.zip` or `.tar.gz`).
  - **Unpacked size:** Sum of regular (non-directory, non-symlink) entry sizes inside the archive (or walked directory), avoiding double counting of framework symlinks inside macOS `.app` bundles.
- **Memory metrics (must include the entire process tree, root + child processes):**
  - **Windows x64:** Private Working Set (`Win32_PerfFormattedData_PerfProc_Process.WorkingSetPrivate`).
  - **macOS arm64:** Physical Footprint (`footprint -f bytes -p <pid>`, falling back to `vmmap -summary <pid>`).
  - **Linux x64:** Proportional Set Size / PSS (`/proc/<pid>/smaps_rollup`, falling back to `/proc/<pid>/smaps`).
- **CPU%:** Sum of CPU percentage across the root process and all descendants, averaged over the sampling window (100% = 1 logical core). Measured separately for `visible` and `minimized` window states in a 5-person voice channel.
- **Cold start:** Elapsed time from process launch to first interactive window (in `ms`).

---

## 2. Measurement Method

### 2.1 Package Size (Automated in CI)

```sh
python3 -B scripts/perf_budget.py size \
  --platform windows-x64 \
  --artifact dist/mumbo-windows-x64.zip \
  --top 10
```

Supported platforms: `windows-x64`, `macos-arm64`, `linux-x64`. The script emits JSON with `compressed_bytes`, `unpacked_bytes`, `entry_count`, `top_entries`, `budgets`, `checks`, and exits non-zero when any budget is exceeded or the artifact is missing.

In [`.github/workflows/rolling-preview.yml`](../.github/workflows/rolling-preview.yml), each platform job runs `perf_budget.py size` immediately after packaging the full client archive (`mumbo-windows-x64.zip`, `mumbo-macos-arm64.zip`, `mumbo-linux-x64.tar.gz`) and fails before artifact upload if a budget is exceeded. Fallback core/CLI bundles are skipped when the full client isn't present.

### 2.2 Runtime Benchmarks (Manual on Real Hosts)

Runtime measurements require real hosts with a display and audio device. Collect **at least 3 runs** per platform and record the commit SHA, OS version, hardware specs, and median values.

Live process-tree sampling examples:

```sh
# macOS arm64 (Physical Footprint + CPU%)
python3 -B scripts/perf_budget.py runtime \
  --platform macos-arm64 \
  --pid <PID> \
  --scenario voice_5p \
  --window-state visible \
  --duration-seconds 60 \
  --interval-seconds 2

# Linux x64 (PSS + CPU%)
python3 -B scripts/perf_budget.py runtime \
  --platform linux-x64 \
  --pid <PID> \
  --scenario voice_5p \
  --window-state minimized \
  --duration-seconds 60 \
  --interval-seconds 2

# Windows x64 (Private Working Set + CPU% via SSH, or local PowerShell)
python3 -B scripts/perf_budget.py runtime \
  --platform windows-x64 \
  --win-host <WIN_SSH_TARGET> \
  --process-name Mumbo.Windows.exe \
  --scenario voice_5p \
  --window-state visible \
  --duration-seconds 60 \
  --interval-seconds 2
```

For Windows 2-client voice verification, [`scripts/qa_win_real_user.py`](../scripts/qa_win_real_user.py) also accepts `--perf-output <path>` (and optional `--perf-process-name`) to invoke `perf_budget.sample_process_tree()` while both clients are joined to a live voice room (`READY_FOR_SFU`). Note that the 2-client probe uses `dotnet` (`WinRealUserProbe.dll`) rather than a 5-person GUI session, so full 5-person GUI baselines must still be captured separately against `Mumbo.Windows.exe`.

Evaluating 3+ recorded runs against [`scripts/perf_budgets.json`](../scripts/perf_budgets.json):

```sh
python3 -B scripts/perf_budget.py runtime \
  --platform windows-x64 \
  --metrics-json path/to/runs.json
```

Expected input schema for `--metrics-json`:

```json
{
  "commit": "<git-sha>",
  "os": "<os-version>",
  "hardware": "<cpu/ram>",
  "runs": [
    {
      "cold_start_ms": 0,
      "idle_memory_mb": 0,
      "voice_5p_memory_mb": 0,
      "voice_5p_60m_memory_mb": 0,
      "voice_5p_cpu_visible_pct": 0,
      "voice_5p_cpu_minimized_pct": 0
    }
  ]
}
```

---

## 3. Package Size Baseline & Budgets

Measured directly using `scripts/perf_budget.py` against the published rolling `preview` release artifacts:

- **Source release:** `preview` (`mumbo-org/mumbo`, built `2026-12-27T00:37:14Z`)
- **Commit:** `4355e368a4f39b8d507a07e2042060fc78ffa59d`
- **Inspection host:** `macOS 27.3.1 (26C91)`, `Apple M5 Max` (18 cores, 48 GiB RAM), `Python 3.13.2`
- **Sample count:** 1 published CI preview archive per platform (GitHub-hosted `windows-latest`, `macos-latest`, `ubuntu-24.04` + `ubuntu-22.04` native libs)
- **Budget formula:** `ceil(baseline_mib * 1.15) * 1024 * 1024` (**+15% headroom**, rounded up to the next whole MiB)

| Platform | Artifact | Entries | Baseline Compressed | Budget Compressed | Headroom | Baseline Unpacked | Budget Unpacked | Headroom |
| --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `windows-x64` | `mumbo-windows-x64.zip` | 279 | `77,292,732 B` (73.71 MiB / 77.29 MB) | `89,128,960 B` (85 MiB) | +15.31% | `201,784,271 B` (192.44 MiB / 201.78 MB) | `232,783,872 B` (222 MiB) | +15.36% |
| `macos-arm64` | `mumbo-macos-arm64.zip` | 134 | `27,492,207 B` (26.22 MiB / 27.49 MB) | `32,505,856 B` (31 MiB) | +18.24% | `82,516,684 B` (78.69 MiB / 82.52 MB) | `95,420,416 B` (91 MiB) | +15.64% |
| `linux-x64` | `mumbo-linux-x64.tar.gz` | 6 | `28,061,881 B` (26.76 MiB / 28.06 MB) | `32,505,856 B` (31 MiB) | +15.84% | `66,468,041 B` (63.39 MiB / 66.47 MB) | `76,546,048 B` (73 MiB) | +15.16% |

### 3.1 Largest Unpacked Entries (Baseline Reference)

- **`windows-x64`** (top 5 of 279, post-#699 CI run `52047435987`): `mumbo_voice.dll` (`29,741,056 B`), `Microsoft.Windows.SDK.NET.dll` (`24,877,600 B`), `Microsoft.ui.xaml.dll` (`14,377,504 B`), `System.Private.CoreLib.dll` (`13,174,568 B`), `System.Private.Xml.dll` (`7,997,264 B`).
  - *Issue `#699` safe reductions (vs. `preview` `81,883,296 B` / 449 entries, updated `2026-12-27T02:39:25Z`):* pruned 2 `.pdb` files, pruned 84 unused locale dirs (168 `.mui` files, keeping `en-US` and `zh-CN`/`zh-Hans`), added `[profile.release]` (`lto = "thin"`, `codegen-units = 1`, `strip = "symbols"`, preserving `panic = "unwind"` for C-ABI `catch_unwind`), and switched zip packaging to DEFLATE level 9. Total savings: **`-4,590,564 B` (`-4.59 MB` / `-5.61%`) compressed**, **`-4,798,004 B` (`-4.80 MB` / `-2.32%`) unpacked**, **-170 entries**.
  - *Why `<= 50 MB` was not forced here:* See Section 3.2 below for the exact component-level before/after breakdown and remaining requirements for a safe follow-up `PublishTrimmed` + `JsonSerializerContext` PR.
- **`macos-arm64`** (top 5 of 134): `Mumbo.app/Contents/MacOS/MumboApp` (`46,144,528 B`), `LiveKitWebRTC` (`30,277,552 B`), `RustLiveKitFFI` (`4,357,280 B`), `TransparentLogoPurpleGlass.png` (`517,790 B`), `TransparentLogoDarkGlass.png` (`368,903 B`).
- **`linux-x64`** (top 5 of 6, local build with the packaging steps of `rolling-preview.yml`): `mumbo-linux` (`34,889,880 B`), `libmumbo_voice.so` (`30,037,536 B`), `libmumbo_core.so` (`1,501,288 B`), `mumbo_voice.h` (`24,761 B`), `mumbo_core.h` (`14,392 B`).
  - *Why the budget went up from 19 / 54 MiB:* the earlier package held a `mumbo-linux` built without `livekit-voice` (mock transport, no audio). The real backend links `libwebrtc` statically, which adds about 27 MB unpacked to `mumbo-linux`. `libmumbo_voice.so` contains a second copy that the GTK client does not load.

### 3.2 Windows x64 Before / After Component Breakdown (Issue `#699`)

Measured directly from the published `preview` `mumbo-windows-x64.zip` (`81,883,296 B`, 449 entries, updated `2026-12-27T02:39:25Z`) and PR CI `Rolling Preview Release` run `52047435987` (`77,292,732 B`, 279 entries):

| Component | Files (B→A) | Unpacked Before → After (MB) | Compressed in Zip Before → After (MB) | Compressed Δ (Bytes) |
| --- | :---: | ---: | ---: | ---: |
| `.NET 8 Runtime & BCL (incl. CRT & diag)` | 180 → 180 | 73.38 → 73.38 | 33.97 → 32.80 | `-1,172,680` |
| `Windows App SDK / WinUI 3 / WebView2 / WinUIEdit` | 62 → 62 | 63.79 → 63.80 | 23.69 → 22.90 | `-787,356` |
| `Rust native DLLs (mumbo_core + mumbo_voice)` | 2 → 2 | 33.18 → 30.87 | 13.63 → 12.40 | `-1,239,556` |
| `CsWinRT (SDK.NET + WinRT.Runtime)` | 2 → 2 | 25.41 → 25.41 | 6.62 → 6.31 | `-313,145` |
| `Win2D (Microsoft.Graphics.Canvas.*)` | 2 → 2 | 2.91 → 2.91 | 0.98 → 0.94 | `-36,568` |
| `Mumbo app (.NET exe/dll/json)` | 5 → 5 | 2.85 → 2.87 | 0.91 → 0.90 | `-11,566` |
| `WinMD metadata` | 19 → 19 | 2.27 → 2.27 | 0.80 → 0.76 | `-39,877` |
| `App Assets` | 3 → 3 | 0.24 → 0.24 | 0.24 → 0.24 | `-204` |
| `Kept locales (en-us, zh-CN)` | 4 → 4 | 0.03 → 0.03 | 0.01 → 0.01 | `-26` |
| `Unused locales (84 langs, .mui only)` | 168 → 0 | 1.76 → 0.00 | 0.56 → 0.00 | `-563,359` |
| `Debug symbols (.pdb)` | 2 → 0 | 0.76 → 0.00 | 0.40 → 0.00 | `-401,543` |
| **Total zip on disk (incl. zip headers)** | **449 → 279** | **206.58 → 201.78** | **81.88 → 77.29** | **`-4,590,564` (-5.61%)** |

Key native binary reductions (unpacked): `mumbo_voice.dll` `32,004,096 B` → `29,741,056 B` (`-2,263,040 B` / `-7.07%`); `mumbo_core.dll` `1,178,112 B` → `1,126,400 B` (`-51,712 B` / `-4.39%`).

**Remaining gap to 50 MB (~27.29 MB):** Safe untrimmed self-contained packaging cannot reach `<= 50 MB`:

- Manual deletion of WinAppSDK/WinUI components is unsafe (`Win2D` is actively used by `LiquidGlassBrush.cs` and `G2CornerClipHelper.cs`; `Mumbo.Windows.dll` embeds an unpackaged SxS manifest referencing `Widgets`, `AppNotification`, and `PushNotification`; `Microsoft.UI.Xaml.Controls.dll` references `WebView2`; `Microsoft.ui.xaml.dll` references `WinUIEdit`), and manual removal of `.NET` diagnostic DLLs (`mscordaccore*`, `mscordbi.dll`, `Microsoft.DiaSymReader.Native.amd64.dll`, `createdump.exe`, `clretwrc.dll`; `2.94 MB` comp) is unsupported on untrimmed self-contained publishes.
- Enabling `PublishTrimmed=true` requires migrating **40 reflection-based `JsonSerializer` call sites across 13 files** to `JsonSerializerContext` source generation, configuring `Microsoft.Windows.CsWinRT 2.1.1+` with zero `IL2*`/`IL3*` trim warnings, validating `Win2D` trim safety, and running clean Windows 10/11 launch smoke tests. (All XAML bindings are already code-behind — `0` `{Binding}` occurrences — so a dedicated follow-up Issue is feasible.)
- **Interim safe budget:** `85 MiB` (`89,128,960 B`) compressed / `222 MiB` (`232,783,872 B`) unpacked (`+15%` headroom over the verified `77.29 MB` / `201.78 MB` build). Re-evaluate toward `50–55 MB` only after the dedicated trimming follow-up lands and passes clean Win10/Win11 QA.

---

## 4. Runtime Baseline & Budgets

All runtime scenarios require a real desktop display, audio device, and a 5-person voice channel. None were executed during Issue `#688` CI harness creation, so every runtime measurement is explicitly recorded as **`unmeasured`**.

| Platform | Memory Metric | Commit | OS / Hardware | Runs | Cold Start (ms) | Idle Mem (MiB) | 5p Voice Mem (MiB) | 60m Voice Mem (MiB) | 5p CPU Visible (%) | 5p CPU Minimized (%) |
| --- | --- | --- | --- | ---: | ---: | ---: | ---: | ---: | ---: | ---: |
| `windows-x64` | Private Working Set | `unmeasured` | `unmeasured` | 0 | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` |
| `macos-arm64` | Physical Footprint | `unmeasured` | `unmeasured` | 0 | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` |
| `linux-x64` | PSS | `unmeasured` | `unmeasured` | 0 | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` | `unmeasured` |

### 4.1 Runtime Budget Status

- **`windows-x64` `voice_5p_memory_mb_max`:** **`< 290.0 MiB`** (`{"limit": 290.0, "op": "lt"}` — product target from Issue `#688`). Gap analysis vs. real baseline will be recorded once 3+ runs are captured on a real Windows host; if the baseline misses `< 290 MiB`, open a follow-up optimization Issue.
- All other runtime budgets in [`scripts/perf_budgets.json`](../scripts/perf_budgets.json) remain `null` (reported as `skipped` by `perf_budget.py`) until 3-run median baselines are measured on real hosts. Never populate budgets with guessed or external numbers.

---

## 5. Updating Baselines & Budgets

1. Capture **≥ 3 runs** on the target host and commit SHA; record raw values, OS, hardware, and median in Section 4.
2. Set runtime budget = measured median + explicitly stated headroom (except fixed product targets like Windows 5p `< 290 MiB`).
3. Lower size budgets in [`scripts/perf_budgets.json`](../scripts/perf_budgets.json) whenever packaging optimizations land (e.g., Issue `#699`).
4. Run `python3 -m unittest discover -s scripts -p 'test_perf_budget.py' -v` and `make test-governance`.
