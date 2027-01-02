# Release Distribution Guide

This guide covers Mumbo's two-workflow release model, platform SemVer stamping, progressive signing secrets, macOS ad-hoc first-run steps for end users, cutting tagged `vX.Y.Z` releases, and issuing emergency `min_supported_version` hotfixes.

For detailed code-signing architecture, certificate rotation, iOS TestFlight, Windows Authenticode/Trusted Signing, and Linux GPG detached-signature procedures, see [`CLIENT_SIGNING_AND_RELEASE.md`](CLIENT_SIGNING_AND_RELEASE.md).

---

## 1. Two-Workflow Release Model

| Workflow | Channel | Trigger | Artifacts | Purpose |
| --- | --- | --- | --- | --- |
| [`.github/workflows/release.yml`](../.github/workflows/release.yml) | `stable` | Tag push `v*.*.*` or `workflow_dispatch` | 6 `mumbo-server-*` binaries (with embedded admin UI), GHCR Docker image (tags only), macOS universal `.dmg` & `.zip`, Windows `x64` `.zip`, Linux `x64` `.tar.gz`, Android universal `.apk` (when signing secrets exist), Web `noarch` `.tar.gz`, `SHA256SUMS`, `update-manifest.json` | Public tagged releases and emergency `min_supported_version` updates |
| [`.github/workflows/rolling-preview.yml`](../.github/workflows/rolling-preview.yml) | `preview` | `push` on `main` (gated by `scripts/rolling_preview_gate.py` with 30-minute cooldown debounce), off-peak `schedule` fallback (`13,43 * * * *`), `workflow_dispatch` on `main`, or PR changes to `rolling-preview.yml` / `scripts/rolling_preview_gate.py` | Unsigned internal Windows, macOS (`arm64`), and Linux (`x64`) preview builds plus `preview` `update-manifest.json` | Internal MVP testing and continuous smoke verification |

On `release.yml`, tagged `v*.*.*` runs strictly forbid `--allow-empty-artifacts`, verify `dist/update-manifest.json` via `scripts/generate_update_manifest.py --verify-only`, and assert that `macos`, `windows`, `linux`, and `web` (plus `android` when `apk_built == 'true'`) are present.

---

## 2. Version Resolution & SemVer Stamping Across All 5 Platforms

The `resolve-version` job computes:

- `VERSION`: `${GITHUB_REF_NAME#v}` on `refs/tags/v*` tags, or `0.0.0-${GITHUB_SHA::7}` on non-tag dispatches (validated as SemVer 2.0.0 without leading `v`).
- `NUMERIC_VERSION`: strictly `Major.Minor.Patch` (prerelease/build metadata stripped) for MSBuild `<Version>`.
- `ANDROID_VERSION_CODE`: deterministic positive integer (`major * 1_000_000 + minor * 1_000 + patch` when non-zero and within `major < 2000`, `minor < 1000`, `patch < 1000`; otherwise clamped `GITHUB_RUN_NUMBER`).

| Platform | Output Artifact(s) | Stamping Mechanism | Size / ABI Guard |
| --- | --- | --- | --- |
| macOS (`universal`) | `Mumbo-<version>-macos-universal.dmg`, `mumbo-macos-universal.zip` | `scripts/package-macos-dmg.sh --version "${VERSION}" --build-number "${GITHUB_RUN_NUMBER}" --bundle-id io.github.mumboorg.mumbo` | `lipo -archs` (`arm64` + `x86_64`), inside-out `codesign --verify --strict` |
| Windows (`x64`) | `mumbo-windows-x64.zip` | `dotnet publish -p:Version="${NUMERIC_VERSION}" -p:InformationalVersion="${VERSION}" -p:IncludeSourceRevisionInInformationalVersion=false` | PDB/locale pruning, DEFLATE-9, `scripts/perf_budget.py size --platform windows-x64` |
| Linux (`x64`) | `mumbo-linux-x64.tar.gz` | Exports `MUMBO_BUILD_VERSION="${VERSION}"` and transiently stamps `clients/linux/Cargo.toml` + `clients/linux/Cargo.lock` in the CI runner workspace (never committed) | `libmumbo_core.so`/`libmumbo_voice.so` on `ubuntu-22.04` (`GLIBC <= 2.35`), GTK4 binary on `ubuntu-24.04` (required `<= 2.35`, weak `<= 2.39`), `scripts/perf_budget.py size --platform linux-x64` |
| Android (`universal`) | `mumbo-android-universal.apk` | `./gradlew :app:assembleRelease -PmumboVersionName="${VERSION}" -PmumboVersionCode="${ANDROID_VERSION_CODE}"` | `apksigner verify` (or `jarsigner -verify` fallback) |
| Web (`noarch`) | `mumbo-web-noarch.tar.gz` | `VITE_MUMBO_VERSION="${VERSION}" npm run build` (`clients/web/vite.config.ts` prefers `VITE_MUMBO_VERSION` over `package.json`) | Zero-CDN `dist/index.html` check + stamped JS bundle assertion |

---

## 3. GitHub Actions Secrets & Progressive Fallback

Configure signing secrets in a protected GitHub Environment or repository Secrets. Never commit certificates, `.p8` keys, `.p12` files, keystores, Team IDs, or passwords.

### macOS Signing & Notarization (6 Secrets)

| Secret Name | Purpose |
| --- | --- |
| `APPLE_DEVELOPER_ID_CERT_P12_BASE64` | Base64-encoded `Developer ID Application` `.p12` certificate |
| `APPLE_DEVELOPER_ID_CERT_PASSWORD` | Password protecting the `.p12` certificate |
| `APPLE_SIGNING_IDENTITY` | Signing identity string (e.g. `Developer ID Application: <Org> (<TEAMID>)`) |
| `APPLE_NOTARY_KEY_BASE64` | Base64-encoded App Store Connect API `.p8` private key |
| `APPLE_NOTARY_KEY_ID` | App Store Connect API Key ID |
| `APPLE_NOTARY_ISSUER_ID` | App Store Connect Issuer UUID |

- **When all 6 are set:** `build-macos-dmg` runs `scripts/package-macos-dmg.sh` with `--require-signing --notarize` (Hardened Runtime, Developer ID signing, notarization, and stapling).
- **When any secret is missing:** `build-macos-dmg` emits a `::warning::` naming only the missing variable names and falls back to `--ad-hoc` (no Hardened Runtime or notarization), still producing and uploading both `Mumbo-<version>-macos-universal.dmg` and `mumbo-macos-universal.zip`.

### Android Release Signing (4 Secrets)

| Secret Name | Purpose |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | Base64-encoded persistent release keystore (`.jks` / `.p12`) |
| `ANDROID_KEYSTORE_PASSWORD` | Keystore password |
| `ANDROID_KEY_ALIAS` | Release signing key alias |
| `ANDROID_KEY_PASSWORD` | Release signing key password |

- **When all 4 are set:** `build-android` decodes the keystore to an ephemeral `mktemp` file (`chmod 600`, deleted via `trap EXIT`), sets `ANDROID_KEYSTORE_PATH` plus the password/alias env vars, builds the signed APK via `clients/android/app/build.gradle.kts`, verifies the signature, and uploads `mumbo-android-universal.apk` (`apk_built=true`).
- **When any secret is missing:** `build-android` emits a `::warning::` naming only the missing variable names and skips building/uploading the APK (`apk_built=false`). `stable` OTA builds **never** fall back to a debug keystore because Android in-place upgrades require one consistent signing certificate.

For iOS App Store/TestFlight, Windows Authenticode/Trusted Signing, and Linux GPG detached-signature secrets and setup, refer to [`CLIENT_SIGNING_AND_RELEASE.md`](CLIENT_SIGNING_AND_RELEASE.md).

---

## 4. macOS Ad-Hoc First-Run Guide (End Users)

When a release DMG/ZIP is built with the `--ad-hoc` fallback (Apple Developer ID / notarization secrets not configured), macOS Gatekeeper warns on first launch because the app is not notarized by Apple.

1. Drag `Mumbo.app` into `/Applications`.
2. **Option A (Finder right-click):** Right-click (or Control-click) `/Applications/Mumbo.app`, choose **Open**, then click **Open** in the confirmation dialog.
3. **Option B (System Settings):** If blocked after double-clicking, open **System Settings -> Privacy & Security**, scroll to the Security notice for `Mumbo`, and click **Open Anyway**.
4. **Option C (Terminal, optional):** After verifying the download against `SHA256SUMS`, remove the quarantine attribute:
   ```bash
   shasum -a 256 -c SHA256SUMS --ignore-missing
   xattr -dr com.apple.quarantine /Applications/Mumbo.app
   ```

Subsequent launches open normally without repeating these steps until the app is replaced by a newer build.

---

## 5. Cutting a Tagged `vX.Y.Z` Release

1. Verify local preflight checks on the release commit:
   ```bash
   ruby -ryaml -e 'Dir[".github/**/*.yml",".github/**/*.yaml","deploy/*.yml","protocol/*.yaml"].each { |f| YAML.load_file(f) }; puts "YAML OK"'
   bash -n scripts/package-macos-dmg.sh && ./scripts/package-macos-dmg.sh --dry-run --mode release --universal --version 0.2.0 --bundle-id io.github.mumboorg.mumbo --ad-hoc --output-dir /tmp/mumbo-rel-dryrun
   rm -rf /tmp/mumbo-rel-dryrun
   python3 -B -m unittest scripts/test_update_manifest.py -v
   make test-governance
   ```
2. Create and push an annotated SemVer tag (leading `v`, matching `v*.*.*`):
   ```bash
   git tag -a v0.2.0 -m "Release v0.2.0"
   git push origin v0.2.0
   ```
3. Wait for the `Release` workflow to finish. It creates/updates the GitHub Release with:
   - `mumbo-server-*` (6 OS/arch binaries with embedded admin UI)
   - `Mumbo-<version>-macos-universal.dmg` and `mumbo-macos-universal.zip`
   - `mumbo-windows-x64.zip`
   - `mumbo-linux-x64.tar.gz`
   - `mumbo-android-universal.apk` (when all 4 `ANDROID_*` secrets are configured)
   - `mumbo-web-noarch.tar.gz`
   - `SHA256SUMS` (all server and client archives; excludes `SHA256SUMS*` and `update-manifest.json`)
   - `update-manifest.json` (schema v1, `channel: "stable"`, verified with `--verify-only`)
   - GHCR image `ghcr.io/<owner>/mumbo-server:v0.2.0` and `:latest`

---

## 6. Emergency `min_supported_version` Hotfix Workflow

When a critical security or protocol issue requires forcing older clients to update via `update-manifest.json` (`min_supported_version`, schema v1 — no breaking schema v2 change required):

1. Trigger `release.yml` manually against the existing release tag ref (`--ref vX.Y.Z`) and pass `min_supported_version` as valid SemVer 2.0.0 **without** a leading `v`:
   ```bash
   gh workflow run release.yml \
     --ref v0.2.0 \
     -f min_supported_version=0.2.0
   ```
2. `resolve-version` validates `min_supported_version` against the SemVer 2.0.0 regex before any build job starts.
3. `publish-release` forwards `--min-supported-version "${MIN_SUPPORTED_VERSION}"` to `scripts/generate_update_manifest.py`, verifies `update-manifest.json` matches the requested value, and refreshes the release assets on tag `v0.2.0`.
4. Confirm the published manifest serves the updated floor:
   ```bash
   curl -fsSL https://github.com/mumbo-org/mumbo/releases/download/v0.2.0/update-manifest.json \
     | python3 -c 'import json,sys; d=json.load(sys.stdin); print(d["version"], d.get("min_supported_version"), [a["platform"] for a in d["artifacts"]])'
   ```
