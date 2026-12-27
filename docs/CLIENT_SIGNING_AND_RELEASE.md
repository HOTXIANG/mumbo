# Client Code Signing, Notarization, and Release Runbook

This runbook documents the release packaging, code signing, notarization, and secret-management norms for all five Mumbo client platforms (**macOS**, **iOS**, **Android**, **Windows**, and **Linux**).

> **Distribution Decision (`#31-D5=C`)**:
> - **macOS**: Universal (`arm64` + `x86_64`) Hardened Runtime notarized `.dmg` distributed via GitHub Releases (not Mac App Store sandbox).
> - **iOS**: Signed `.ipa` distributed via Apple TestFlight and App Store Connect.
> - **Android / Windows / Linux**: Signed platform-native packages with verifiable `SHA256SUMS`.

---

## 1. Official Platform Identifiers (`#31-D6`)

All official release and preview identifiers are anchored under `io.github.mumboorg.mumbo`:

| Platform | Identifier Type | Official Value |
| --- | --- | --- |
| macOS (Release) | `CFBundleIdentifier` | `io.github.mumboorg.mumbo` |
| macOS (Preview) | `CFBundleIdentifier` | `io.github.mumboorg.mumbo.apple.preview` |
| iOS (Release) | `CFBundleIdentifier` | `io.github.mumboorg.mumbo` |
| Apple Shared | App Group | `group.io.github.mumboorg.mumbo` |
| Android | `applicationId` | `io.github.mumboorg.mumbo.android` |
| Windows | Package / App Identity | `io.github.mumboorg.mumbo.windows` |
| Linux | GTK / D-Bus Application ID | `io.github.mumboorg.mumbo.linux` |

---

## 2. Secret-Management Norms (Zero Keys in Repo)

1. **Never commit credentials**: Certificates (`.p12`, `.pfx`, `.cer`), private keys (`.p8`, `.pem`, `.asc`, `.jks`, `.keystore`), provisioning profiles (`.mobileprovision`), API tokens, or personal Apple Team IDs MUST NEVER be committed to git.
2. **GitHub Actions Environments**: Store all production signing secrets in a protected GitHub Environment (e.g. `release`) with required reviewers and branch/tag protection (`v*.*.*`).
3. **Graceful Secret-Gated CI**: Release workflows must check for secret presence at runtime and skip signing/notarization cleanly (with a `::notice::`) when secrets are absent—e.g. on forks or dry-run dispatches—without failing CI.
4. **Ephemeral Runner Storage**: Decode base64 secrets into a `mktemp -d` directory with `chmod 600` (and an ephemeral macOS keychain for `.p12` imports), and always remove them via `trap cleanup EXIT`.
5. **Rotation & Revocation**:
   - Rotate App Store Connect API keys (`.p8`), GPG subkeys, and service account credentials annually or immediately upon suspected exposure.
   - Revoke compromised Developer ID / Apple Distribution / Authenticode certificates via the respective vendor portal and issue a fresh release build.

---

## 3. macOS — Universal Hardened Runtime Notarized DMG

### Packaging Script & Workflow

- **Script**: [`scripts/package-macos-dmg.sh`](../scripts/package-macos-dmg.sh)
- **Release Workflow**: [`.github/workflows/release.yml`](../.github/workflows/release.yml) (`build-macos-dmg` job)
- **Preview Workflow**: [`.github/workflows/rolling-preview.yml`](../.github/workflows/rolling-preview.yml) (reuses `--mode app-only --ad-hoc`)

### Inside-Out Per-Mach-O Signing Rule (No `codesign --deep`)

`codesign --deep` is **explicitly prohibited** (per Apple Technical Note TN3127): it applies identical entitlements indiscriminately across nested binaries and can silently leave Mach-O frameworks or SwiftPM resource bundles improperly sealed for Hardened Runtime notarization.

`scripts/package-macos-dmg.sh` enforces strict inside-out signing:

1. **Universal binary**: Builds `arm64` + `x86_64` via `swift build -c release --arch arm64 --arch x86_64 --product MumboApp` and verifies both slices with `lipo -archs`.
2. **Bundle assembly**: Populates `Mumbo.app/Contents/{MacOS,Frameworks,Resources}`, copies embedded `.framework` and `.bundle` payloads with `ditto`, ensures `@executable_path/../Frameworks` in `LC_RPATH`, and writes `Info.plist` with `NSMicrophoneUsageDescription`.
3. **Hardened Runtime entitlements**: Minimal entitlements (`com.apple.security.device.audio-input`, `com.apple.security.network.client`) without disabling library validation.
4. **Inside-out `codesign`**:
   - Discover all nested Mach-O files under `Contents/Frameworks`, `Contents/PlugIns`, `Contents/Helpers`, and `Contents/Resources`, sorted deepest-path-first, and sign each individually with `--force --options runtime --timestamp`.
   - Sign each `.framework` bundle and each `Info.plist`-backed `.bundle` individually (skipping flat resource-only SwiftPM `.bundle` directories).
   - Sign `Contents/MacOS/MumboApp` with `--entitlements`.
   - Sign top-level `Mumbo.app` with `--entitlements`.
   - Verify every framework and `Mumbo.app` with `codesign --verify --strict --verbose=2`.
5. **DMG, Notarization, Stapling, and Checksums**:
   - Stage `Mumbo.app` + `/Applications` symlink and build compressed UDZO DMG via `hdiutil create`.
   - Sign the `.dmg` with Developer ID + `--timestamp`.
   - Submit via `xcrun notarytool submit ... --wait` using an App Store Connect API `.p8` key.
   - Staple and validate via `xcrun stapler staple` + `xcrun stapler validate`.
   - Verify Gatekeeper acceptance via `spctl --assess --type open --context context:primary-signature --verbose=2`.
   - Emit `SHA256SUMS.macos` (merged into release `SHA256SUMS`).

### Required GitHub Actions Secrets (macOS)

| Secret Name | Purpose |
| --- | --- |
| `APPLE_DEVELOPER_ID_CERT_P12_BASE64` | Base64-encoded `Developer ID Application` `.p12` certificate |
| `APPLE_DEVELOPER_ID_CERT_PASSWORD` | Password protecting the `.p12` archive |
| `APPLE_SIGNING_IDENTITY` | Signing identity string (e.g. `Developer ID Application: <Org> (<TEAMID>)`) |
| `APPLE_NOTARY_KEY_BASE64` | Base64-encoded App Store Connect API `.p8` private key |
| `APPLE_NOTARY_KEY_ID` | App Store Connect API Key ID |
| `APPLE_NOTARY_ISSUER_ID` | App Store Connect Issuer UUID |

### Local Preflight Verification (Linux or macOS, No Secrets Required)

```bash
bash -n scripts/package-macos-dmg.sh
./scripts/package-macos-dmg.sh --dry-run --version 0.1.0 --output-dir dist
```

---

## 4. iOS — TestFlight & App Store Connect

### Distribution Model

- Target: iOS 17+ (`clients/apple`), `CFBundleIdentifier = io.github.mumboorg.mumbo`, App Group `group.io.github.mumboorg.mumbo`.
- Required Info.plist keys: `NSMicrophoneUsageDescription`, `UIBackgroundModes` (`audio` / `voip` as applicable), and Apple Privacy Manifest (`PrivacyInfo.xcprivacy`).

### App Project

- Project: `clients/apple/iOSApp/Mumbo.xcodeproj`, scheme `Mumbo`. It compiles `Sources/MumboApp/MumboApp.swift` and links the local Swift package.
- Bundle ID: `io.github.mumboorg.mumbo`. The app does not use the App Group yet, so no profile needs that capability.
- To run on your own iPhone, open the project in Xcode, choose your team under Signing & Capabilities and, for a personal team, a unique bundle ID. Do not commit either change.
- `MUMBO_CALLKIT_ENABLED` (default `YES`) turns the system call screen on. With `NO`, voice still runs in the background through the `audio` mode. Apple removes apps with active CallKit from the China mainland App Store, so build that version with `MUMBO_CALLKIT_ENABLED=NO`.

Test these on a physical iPhone before a release, because the Simulator has no CallKit audio:

1. Two-way voice for 30 minutes with the screen locked, and again with another app open.
2. Mute, unmute and end from the system call screen.
3. An incoming phone call, both declined and answered, and voice after it ends.
4. Speaker, receiver and Bluetooth changes during a background call.
5. The first check again with `MUMBO_CALLKIT_ENABLED=NO`.

### Release Pipeline Steps

1. Import `Apple Distribution` certificate (`.p12`) into an ephemeral CI keychain and install the App Store provisioning profile into `~/Library/MobileDevice/Provisioning Profiles/`.
2. Archive with `xcodebuild archive -project clients/apple/iOSApp/Mumbo.xcodeproj -scheme Mumbo -destination 'generic/platform=iOS' -archivePath build/Mumbo.xcarchive`.
3. Export signed `.ipa` with `xcodebuild -exportArchive` using an `ExportOptions.plist` with `method = app-store-connect` and `signingStyle = manual` (injecting the Team ID at runtime from secrets—never committed).
4. Upload to TestFlight / App Store Connect using `xcrun altool --upload-app` or `xcrun notarytool` / App Store Connect API with the `.p8` key (`APPLE_NOTARY_KEY_BASE64`, `APPLE_NOTARY_KEY_ID`, `APPLE_NOTARY_ISSUER_ID`).

### Required GitHub Actions Secrets (iOS)

| Secret Name | Purpose |
| --- | --- |
| `IOS_DIST_CERT_P12_BASE64` | Base64-encoded `Apple Distribution` `.p12` certificate |
| `IOS_DIST_CERT_PASSWORD` | Password protecting the iOS `.p12` archive |
| `IOS_PROVISIONING_PROFILE_BASE64` | Base64-encoded App Store `.mobileprovision` profile |
| `APPLE_TEAM_ID` | Apple Developer Team ID (injected at runtime only) |
| `APPLE_NOTARY_KEY_BASE64` | Base64-encoded App Store Connect API `.p8` key |
| `APPLE_NOTARY_KEY_ID` | App Store Connect API Key ID |
| `APPLE_NOTARY_ISSUER_ID` | App Store Connect Issuer UUID |

---

## 5. Android — Google Play App Signing (AAB / APK)

### Distribution Model

- Target: `clients/android`, `applicationId = io.github.mumboorg.mumbo.android`.
- Use **Google Play App Signing**: Google manages the final app signing key while CI holds only the replaceable **upload keystore** (PKCS#12 / `.jks`).
- Never hardcode keystore paths, aliases, or passwords in `clients/android/app/build.gradle.kts`; read them exclusively from environment variables at release build time.

### Release Pipeline Steps

1. Decode `ANDROID_KEYSTORE_BASE64` into an ephemeral temp file (`chmod 600`) deleted via `trap`.
2. Build signed release App Bundle: `./gradlew :app:bundleRelease` (and optionally `:app:assembleRelease` for direct GitHub Release APK verification).
3. Verify signature with `apksigner verify --verbose` / `jarsigner -verify`.
4. Upload `.aab` to Google Play internal/beta/production track using the Play Developer API service account, and record `SHA256SUMS` for any direct-download APK.

### Required GitHub Actions Secrets (Android)

| Secret Name | Purpose |
| --- | --- |
| `ANDROID_KEYSTORE_BASE64` | Base64-encoded upload keystore (`.jks` / `.p12`) |
| `ANDROID_KEYSTORE_PASSWORD` | Keystore password |
| `ANDROID_KEY_ALIAS` | Upload key alias |
| `ANDROID_KEY_PASSWORD` | Upload key password |
| `GOOGLE_PLAY_SERVICE_ACCOUNT_JSON` | Service account JSON for Play Developer API uploads (optional for GitHub-only releases) |

---

## 6. Windows — Authenticode / Trusted Signing

### Distribution Model

- Target: `clients/windows` (WinUI 3 + `mumbo_core.dll` + `mumbo_voice.dll`), identity `io.github.mumboorg.mumbo.windows`.
- Every native binary (`Mumbo.Windows.exe`, `mumbo_core.dll`, `mumbo_voice.dll`) and outer installer/archive (`.msix` / `.exe` installer) must be Authenticode-signed with SHA-256 and an RFC 3161 timestamp server so signatures remain valid after certificate expiration.

### Recommended Signing Backend

- **Preferred (Keyless / HSM-backed)**: **Azure Trusted Signing** (or cloud KMS EV certificate) authenticated via GitHub OIDC (`AZURE_CLIENT_ID`, `AZURE_TENANT_ID`, `AZURE_SUBSCRIPTION_ID`), avoiding long-lived `.pfx` files altogether.
- **Fallback (`.pfx` secret)**: Decode `WINDOWS_CODESIGN_PFX_BASE64` to a temp file and invoke:
  ```powershell
  signtool.exe sign /fd SHA256 /tr http://timestamp.digicert.com /td SHA256 /f "$env:TEMP\cert.pfx" /p "$env:WINDOWS_CODESIGN_PFX_PASSWORD" <binary>
  ```
- Verify with `signtool.exe verify /pa /v <binary>` and emit `SHA256SUMS`.

### Required GitHub Actions Secrets (Windows)

| Secret Name | Purpose |
| --- | --- |
| `AZURE_CLIENT_ID` / `AZURE_TENANT_ID` / `AZURE_SUBSCRIPTION_ID` | OIDC credentials for Azure Trusted Signing (preferred) |
| `WINDOWS_CODESIGN_PFX_BASE64` | Base64-encoded Authenticode `.pfx` (fallback if not using Trusted Signing) |
| `WINDOWS_CODESIGN_PFX_PASSWORD` | Password protecting the `.pfx` file |

---

## 7. Linux — GPG Detached Signatures & Package Integrity

### Distribution Model

- Target: `clients/linux` (GTK4/libadwaita + glibc 2.35 native FFI libs `libmumbo_core.so` / `libmumbo_voice.so`), app ID `io.github.mumboorg.mumbo.linux`.
- Distribution artifacts:
  - Release tarball (`mumbo-linux-x64.tar.gz`) with `SHA256SUMS` and detached ASCII-armored GPG signature (`SHA256SUMS.asc`).
  - Optional Sigstore **Cosign** keyless OIDC bundle (`SHA256SUMS.bundle`) for supply-chain transparency.
  - Downstream packages: Flatpak (OSTree signing handled by Flathub) and optional `.deb` / `.rpm` repository metadata signing.

### Release Pipeline Steps

1. Import the dedicated CI signing subkey (`LINUX_GPG_PRIVATE_KEY_BASE64`) into an ephemeral `GNUPGHOME` (`mktemp -d`, `chmod 700`, removed on exit).
2. Generate `SHA256SUMS` for all release tarballs and binaries.
3. Produce detached signature:
   ```bash
   gpg --batch --yes --pinentry-mode loopback \
     --passphrase-fd 0 --armor --detach-sign \
     --output SHA256SUMS.asc SHA256SUMS <<< "${LINUX_GPG_PASSPHRASE}"
   ```
4. Publish the public key fingerprint in the release notes and repository security documentation so users can verify downloads with `gpg --verify SHA256SUMS.asc SHA256SUMS && sha256sum -c SHA256SUMS`.

### Required GitHub Actions Secrets (Linux)

| Secret Name | Purpose |
| --- | --- |
| `LINUX_GPG_PRIVATE_KEY_BASE64` | Base64-encoded ASCII-armored GPG signing subkey (master key stays offline) |
| `LINUX_GPG_PASSPHRASE` | Passphrase for the GPG signing subkey |

---

## 8. Release Verification Checklist

Before cutting a tagged release (`v*.*.*`):

```bash
# 1. Governance & shell script syntax checks
make test-governance

# 2. macOS packager preflight (works on Linux and macOS with zero secrets)
./scripts/package-macos-dmg.sh --dry-run --version 0.1.0 --output-dir dist

# 3. Workflow YAML validation
ruby -ryaml -e 'Dir[".github/**/*.yml",".github/**/*.yaml"].each { |f| YAML.load_file(f) }; puts "YAML OK"'
```
