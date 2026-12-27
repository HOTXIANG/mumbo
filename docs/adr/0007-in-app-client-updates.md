# ADR 0007: In-App Client Updates & `update-manifest.json` Contract

- **Status**: Accepted
- **Date**: 2026-12-27
- **Tracking**: `#762` (Unblocks `upd-2`–`upd-7`; Related: [`ADR 0001`](0001-livekit-backend.md), [`ADR 0002`](0002-native-client-sdks.md), [`ADR 0003`](0003-ai-native-mcp.md), [`ADR 0006`](0006-on-device-neural-3a-and-bvc.md))

---

## 1. Context & Approved Decisions

Mumbo builds release and rolling-preview artifacts via [`.github/workflows/release.yml`](../../.github/workflows/release.yml) and [`.github/workflows/rolling-preview.yml`](../../.github/workflows/rolling-preview.yml), publishing flat `SHA256SUMS` text files alongside server binaries (`mumbo-server-*`) and client bundles (`*.dmg`, `mumbo-macos-arm64.zip`, `mumbo-windows-x64.zip`, `mumbo-linux-x64.tar.gz`, `*.apk`).

Previously, clients had no machine-readable update feed, no release channel distinction (`stable` vs `preview`), no structured platform/arch/format metadata, and no contract for custom mirror or self-hosted manifest overrides.

The following architecture decisions are **accepted and frozen** for v1:

1. **Direct GitHub Releases Source:** Updates are published directly to GitHub Releases on `mumbo-org/mumbo` alongside each release's platform artifacts — no dedicated update-server backend is required.
2. **Release Channels:**
   - `stable` (default): versioned releases tagged `v*.*.*`.
   - `preview` (opt-in): rolling prerelease published under tag `preview` (`prerelease: true`, `make_latest: "false"`).
3. **Transport & Integrity:**
   - Every manifest URL, download URL, mirror URL, and release-notes URL **MUST** use `https://` with **no embedded userinfo** (`user:pass@`).
   - Downgrading to `http://` (including across HTTP redirects) **MUST** be rejected.
   - Every downloadable artifact **MUST** carry an exact byte size (`1..=1073741824`, 1 GiB cap) and a 64-character lowercase hexadecimal `sha256` digest verified before installation or extraction.
4. **Mirror / Self-Hosted Override:** Clients may optionally configure a custom HTTPS mirror base URL or a self-hosted `update-manifest.json` URL. All resolved download URLs from overrides **MUST** still satisfy HTTPS-only (no userinfo) and exact SHA-256 verification.
5. **Per-Platform Install Boundaries:** Clients perform updates according to platform distribution rules (`install_mode`):
   - **Desktop (`macos`, `windows`, `linux`) — `in_app_replace`:** In-app download, SHA-256 verification, staged replacement, and restart.
   - **Android (`android`) — `apk_package_installer`:** In-app APK download, SHA-256 verification, and install via Android `PackageInstaller`.
   - **iOS / iPadOS (`ios`) — `external_release_link`:** Surface version/release notes and open an external App Store or release URL (no `filename`, `sha256`, or `size_bytes` fields in manifest).
   - **Web (`web`) — `web_reload`:** Display a non-intrusive reload prompt once a new web bundle is detected.
6. **Active-Call Non-Interruption Invariant:** Clients **MUST NEVER** interrupt, disconnect, or restart during an active voice call without explicit user confirmation. Update installation/restart must be deferred until the user confirms or exits the active call.

---

## 2. Canonical Manifest Contract (`update-manifest.json` v1)

The machine-readable schema is defined in [`../../protocol/update-manifest.schema.json`](../../protocol/update-manifest.schema.json) (JSON Schema Draft 2020-12, `additionalProperties: false`).

Synthetic verification fixtures live under [`../../protocol/fixtures/update-manifest/`](../../protocol/fixtures/update-manifest/):

- Valid sample covering all 6 platforms: [`manifest.sample.json`](../../protocol/fixtures/update-manifest/manifest.sample.json)
- Negative test vectors: [`invalid-cases.json`](../../protocol/fixtures/update-manifest/invalid-cases.json)

All fixtures strictly use RFC 2606 non-routable `https://example.invalid/...` URLs and synthetic SHA-256 digests.

### Required & Optional Fields

- **Top-level required:** `schema_version` (`1`), `channel` (`stable` | `preview`), `version` (SemVer 2.0.0 without leading `v`), `tag`, `generated_at` (RFC 3339 UTC `date-time`), `artifacts` (1..32 entries).
- **Top-level optional:** `min_supported_version`, `release_notes_url` (HTTPS, no userinfo), `release_notes_markdown` (max 16,384 chars).
- **Artifact required:** `platform`, `arch`, `format`, `install_mode`, `url` (HTTPS, no userinfo).
- **Artifact optional:** `mirror_urls` (max 16 unique HTTPS URLs, no userinfo), `min_os_version` (max 32 chars).
- **Conditional integrity fields (schema `if`/`then`/`else`):**
  - When `install_mode == "external_release_link"`: `filename`, `sha256`, and `size_bytes` **MUST** be omitted.
  - For all downloadable modes (`in_app_replace`, `apk_package_installer`, `web_reload`): `filename` (path-traversal-safe basename, no `/`, `\`, or `..`), `sha256` (64-char lowercase hex), and `size_bytes` (`1..=1073741824`) are **required**.
- **Uniqueness invariant:** No two entries in `artifacts` may share the same `(platform, arch, format)` tuple. Enforced by the generator and client parsers.

### Non-Circular `SHA256SUMS`

`SHA256SUMS` continues to hash release binary/archive artifacts only. It does **not** self-hash or include `update-manifest.json`, avoiding any circular digest dependency. The generator cross-checks every classified client artifact against `SHA256SUMS` and emits `dist/update-manifest.json` alongside `dist/*` for release upload.

---

## 3. Generator & Release Workflow Integration

- [`../../scripts/generate_update_manifest.py`](../../scripts/generate_update_manifest.py) is a zero-new-dependency Python 3 stdlib CLI that:
  - Scans a release artifact directory (e.g., `dist/`), skipping non-client helper/server files (`mumbo-server-*`, `mumbo-core-*`, `mumbo-apple-mcp-*`, `SHA256SUMS*`, `update-manifest.json`).
  - Classifies client artifacts (`Mumbo-<ver>-macos-<arch>.dmg`, `mumbo-macos-<arch>.zip`, `mumbo-windows-<arch>.zip`, `mumbo-linux-<arch>.tar.gz`, `*.apk`, and web bundles).
  - Computes SHA-256 and byte sizes and verifies consistency against `--sha256sums` when provided (failing non-zero on missing/mismatched digests).
  - Supports `--allow-empty-artifacts` for server-only `release.yml` runs where optional signed client artifacts (e.g., notarized macOS DMG) are not built; checksum mismatches and invalid artifacts still fail unconditionally.
  - Supports `--verify-only <manifest.json>` for standalone contract validation in CI.
  - Emits deterministic UTF-8 JSON (`sort_keys=True`, trailing newline, sorted artifact list).
- Wired into:
  - `.github/workflows/release.yml` (`publish-release`, `channel: stable`, `--allow-empty-artifacts`).
  - `.github/workflows/rolling-preview.yml` (`publish-rolling`, `channel: preview`, `tag: preview`, strict non-empty artifacts).

---

## 4. Trust-Model Boundary (v1)

v1 relies on **HTTPS transport integrity (TLS)** to GitHub Releases (or user-configured HTTPS mirror) plus **64-char lowercase hex SHA-256 verification** against `update-manifest.json`, complemented by existing OS-layer code signing and notarization (e.g., Apple Developer ID signing and notarization in [`../../scripts/package-macos-dmg.sh`](../../scripts/package-macos-dmg.sh)).

**Explicitly deferred out of v1:** Detached manifest signatures (Ed25519 / minisign / Sigstore) and key-rotation infrastructure. If threat-model requirements expand to defend against compromised release hosting or untrusted HTTP mirrors without pinned TLS origins, a future `schema_version: 2` ADR may introduce detached manifest signatures alongside `SHA256` verification.

---

## 5. Downstream Implementation Split

| Track | Module / Scope | Depends On |
| --- | --- | --- |
| `#762` | `protocol/` / `scripts/` / `.github/workflows/`: ADR 0007, schema, fixtures, generator, workflow wiring *(this ADR)* | None |
| `upd-2` | `clients/apple`: macOS in-app updater + iOS external release link UX | `#762` |
| `upd-3` | `core/crates/mumbo-core`: Shared Rust manifest parser, version comparison, verifier, and C ABI | `#762` |
| `upd-4` | `clients/windows`: WinUI 3 in-app updater consuming `mumbo-core` | `#762`, `upd-3` |
| `upd-5` | `clients/linux`: GTK4/libadwaita in-app updater consuming `mumbo-core` | `#762`, `upd-3` |
| `upd-6` | `clients/android`: Kotlin APK downloader + `PackageInstaller` flow | `#762` |
| `upd-7` | `clients/web`: Non-intrusive reload prompt on new `web_bundle` version | `#762` |

---

## 6. Consequences & Alternatives Considered

### Consequences
- **Positive:** Single strict contract shared across all 6 platforms; zero extra infrastructure or runtime services; safe mirror overrides; deterministic CI generation; non-disruptive voice-call behavior.
- **Trade-offs:** Without detached manifest signatures in v1, clients trust TLS origin authentication for the manifest host (GitHub Releases by default or user-chosen HTTPS mirror).

### Alternatives Rejected
- **Dedicated update control-plane API:** Rejected for v1 — adds operational burden when GitHub Releases already hosts artifacts with CDN delivery and TLS.
- **Parsing flat `SHA256SUMS` directly in clients:** Rejected — lacks channel metadata, platform/arch/format classification, `install_mode`, `min_supported_version`, release notes, and external-link handling for iOS.
- **Detached Ed25519 / minisign / Sigstore in v1:** Deferred — adds offline key management and rotation complexity before the basic update pipeline is shipped across platforms.
- **Automatic restart during voice calls:** Rejected — breaks real-time conversations unpredictably.

---

## 7. References

- [`protocol/update-manifest.schema.json`](../../protocol/update-manifest.schema.json)
- [`protocol/fixtures/update-manifest/manifest.sample.json`](../../protocol/fixtures/update-manifest/manifest.sample.json)
- [`protocol/fixtures/update-manifest/invalid-cases.json`](../../protocol/fixtures/update-manifest/invalid-cases.json)
- [`scripts/generate_update_manifest.py`](../../scripts/generate_update_manifest.py)
- [`scripts/package-macos-dmg.sh`](../../scripts/package-macos-dmg.sh)
- [`.github/workflows/release.yml`](../../.github/workflows/release.yml)
- [`.github/workflows/rolling-preview.yml`](../../.github/workflows/rolling-preview.yml)
- [`ADR 0002: Native Client SDKs`](0002-native-client-sdks.md)
- [`ADR 0006: On-Device Neural 3A and BVC`](0006-on-device-neural-3a-and-bvc.md)
