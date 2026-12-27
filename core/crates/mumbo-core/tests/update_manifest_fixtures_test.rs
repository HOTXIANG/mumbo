use std::cmp::Ordering;
use std::fs;
use std::path::{Path, PathBuf};
use std::sync::atomic::{AtomicU64, Ordering as AtomicOrdering};

use mumbo_core::{
    compare_semver, evaluate_update, is_valid_update_filename,
    parse_and_validate_update_manifest_json, parse_semver, resolve_manifest_url, select_artifact,
    sha256_hex, validate_update_manifest, verify_artifact_bytes, verify_artifact_file, UpdateArch,
    UpdateChannel, UpdateCheckOutcome, UpdateCheckResult, UpdateFormat, UpdateInstallMode,
    UpdateManifestError, UpdatePlatform, MAX_RELEASE_NOTES_LEN, MAX_UPDATE_ARTIFACTS,
    MAX_UPDATE_ARTIFACT_BYTES, MAX_UPDATE_MIRROR_URLS,
};
use serde::Deserialize;
use serde_json::Value;

static TEMP_DIR_COUNTER: AtomicU64 = AtomicU64::new(1);

struct TempDir {
    path: PathBuf,
}

impl TempDir {
    fn new(prefix: &str) -> Self {
        let seq = TEMP_DIR_COUNTER.fetch_add(1, AtomicOrdering::Relaxed);
        let dir = std::env::temp_dir().join(format!(
            "mumbo_update_test_{prefix}_{}_{}",
            std::process::id(),
            seq
        ));
        let _ = fs::remove_dir_all(&dir);
        fs::create_dir_all(&dir).expect("create temp test dir");
        Self { path: dir }
    }

    fn path(&self) -> &Path {
        &self.path
    }
}

impl Drop for TempDir {
    fn drop(&mut self) {
        let _ = fs::remove_dir_all(&self.path);
    }
}

fn load_update_fixture(name: &str) -> String {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../protocol/fixtures/update-manifest")
        .join(name);
    fs::read_to_string(&path)
        .unwrap_or_else(|err| panic!("failed to read fixture {}: {}", path.display(), err))
}

#[derive(Debug, Deserialize)]
struct InvalidCasesFile {
    cases: Vec<InvalidCase>,
}

#[derive(Debug, Deserialize)]
struct InvalidCase {
    name: String,
    expected_error_path: String,
    reason: String,
    manifest: Value,
}

#[test]
fn valid_sample_manifest_parses_and_round_trips() {
    let raw = load_update_fixture("manifest.sample.json");
    let manifest =
        parse_and_validate_update_manifest_json(&raw).expect("sample manifest must be valid");
    assert_eq!(manifest.schema_version, 1);
    assert_eq!(manifest.channel, UpdateChannel::Stable);
    assert_eq!(manifest.version, "0.2.0");
    assert_eq!(manifest.tag, "v0.2.0");
    assert_eq!(manifest.min_supported_version.as_deref(), Some("0.1.0"));
    assert_eq!(manifest.artifacts.len(), 6);

    // Ensure every platform in the fixture validates cleanly and round-trips.
    let reencoded = serde_json::to_string(&manifest).expect("serialize manifest");
    let reparsed = parse_and_validate_update_manifest_json(&reencoded)
        .expect("re-serialized sample manifest must stay valid");
    assert_eq!(reparsed, manifest);

    let ios = select_artifact(&manifest, UpdatePlatform::Ios, UpdateArch::Arm64)
        .expect("ios falls back to universal");
    assert_eq!(ios.arch, UpdateArch::Universal);
    assert_eq!(ios.install_mode, UpdateInstallMode::ExternalReleaseLink);
    assert!(ios.filename.is_none());
    assert!(ios.sha256.is_none());
    assert!(ios.size_bytes.is_none());
}

#[test]
fn all_invalid_fixture_cases_are_rejected() {
    let raw = load_update_fixture("invalid-cases.json");
    let file: InvalidCasesFile = serde_json::from_str(&raw).expect("parse invalid-cases.json");
    assert_eq!(
        file.cases.len(),
        33,
        "expected all 33 canonical invalid fixture vectors"
    );

    for case in &file.cases {
        let manifest_json =
            serde_json::to_string(&case.manifest).expect("serialize invalid case manifest");
        let err = parse_and_validate_update_manifest_json(&manifest_json).expect_err(&format!(
            "case '{}' (path: {}) must be rejected: {}",
            case.name, case.expected_error_path, case.reason
        ));
        assert!(
            !err.code().is_empty(),
            "case '{}' must yield a non-empty error code",
            case.name
        );
    }
}

#[test]
fn additional_manifest_bounds_and_filename_rules() {
    let raw = load_update_fixture("manifest.sample.json");
    let base = parse_and_validate_update_manifest_json(&raw).expect("valid base manifest");

    // Reject release notes exceeding MAX_RELEASE_NOTES_LEN.
    let mut too_long_notes = base.clone();
    too_long_notes.release_notes_markdown = Some("a".repeat(MAX_RELEASE_NOTES_LEN + 1));
    assert!(validate_update_manifest(&too_long_notes).is_err());

    // Reject mirror_urls > MAX_UPDATE_MIRROR_URLS.
    let mut too_many_mirrors = base.clone();
    too_many_mirrors.artifacts[0].mirror_urls = (0..=MAX_UPDATE_MIRROR_URLS)
        .map(|i| format!("https://mirror{i}.example.invalid/mumbo.apk"))
        .collect();
    assert!(validate_update_manifest(&too_many_mirrors).is_err());

    // Reject artifacts > MAX_UPDATE_ARTIFACTS.
    let mut too_many_artifacts = base.clone();
    too_many_artifacts.artifacts = (0..=MAX_UPDATE_ARTIFACTS)
        .map(|_| base.artifacts[0].clone())
        .collect();
    assert!(validate_update_manifest(&too_many_artifacts).is_err());

    // Reject bad filename edge cases.
    assert!(is_valid_update_filename("Mumbo-0.2.0-macos-universal.dmg"));
    assert!(is_valid_update_filename("mumbo_linux.tar.gz"));
    assert!(!is_valid_update_filename(""));
    assert!(!is_valid_update_filename(".hidden"));
    assert!(!is_valid_update_filename("-dash"));
    assert!(!is_valid_update_filename("../evil.zip"));
    assert!(!is_valid_update_filename("a/b.zip"));
    assert!(!is_valid_update_filename("a\\b.zip"));
    assert!(!is_valid_update_filename("mumbo..zip"));
    assert!(!is_valid_update_filename(&"a".repeat(129)));
}

#[test]
fn semver_precedence_and_strict_parsing() {
    let ordered = [
        "1.0.0-alpha",
        "1.0.0-alpha.1",
        "1.0.0-alpha.beta",
        "1.0.0-beta",
        "1.0.0-beta.2",
        "1.0.0-beta.11",
        "1.0.0-rc.1",
        "1.0.0",
    ];
    for pair in ordered.windows(2) {
        assert_eq!(
            compare_semver(pair[0], pair[1]).expect("valid semver pair"),
            Ordering::Less,
            "expected {} < {}",
            pair[0],
            pair[1]
        );
        assert_eq!(
            compare_semver(pair[1], pair[0]).expect("valid semver pair"),
            Ordering::Greater,
            "expected {} > {}",
            pair[1],
            pair[0]
        );
    }

    // Build metadata is ignored for equality and ordering.
    let b1 = parse_semver("1.0.0+build.1").expect("parse b1");
    let b2 = parse_semver("1.0.0+build.2").expect("parse b2");
    assert_eq!(b1, b2);
    assert_eq!(b1.cmp(&b2), Ordering::Equal);
    assert_eq!(b1.to_string(), "1.0.0+build.1");
    assert_eq!(
        compare_semver("1.0.0+build.1", "1.0.0+build.2"),
        Ok(Ordering::Equal)
    );

    // Very large numeric prerelease identifiers compare numerically without overflow.
    assert_eq!(
        compare_semver("1.0.0-9", "1.0.0-100000000000000000000"),
        Ok(Ordering::Less)
    );
    assert_eq!(compare_semver("1.0.0-1", "1.0.0-alpha"), Ok(Ordering::Less));

    // Invalid forms are rejected strictly.
    for bad in [
        "v1.0.0",
        "01.0.0",
        "1.01.0",
        "1.0.01",
        "1.0.0-01",
        "1.0.0-alpha.02",
        "1.0",
        "1.0.0-",
        "1.0.0+",
        "",
    ] {
        assert!(
            parse_semver(bad).is_err(),
            "expected invalid semver to be rejected: {bad:?}"
        );
    }
}

#[test]
fn resolve_manifest_url_enforces_https_and_no_userinfo() {
    let base = "https://example.invalid/mumbo/releases/";
    assert_eq!(
        resolve_manifest_url(base, UpdateChannel::Stable, None).expect("default stable"),
        "https://example.invalid/mumbo/releases/stable/update-manifest.json"
    );
    assert_eq!(
        resolve_manifest_url(
            "https://example.invalid/mumbo/releases",
            UpdateChannel::Preview,
            Some("")
        )
        .expect("empty override falls back"),
        "https://example.invalid/mumbo/releases/preview/update-manifest.json"
    );
    assert_eq!(
        resolve_manifest_url(
            base,
            UpdateChannel::Stable,
            Some("https://mirror.example.invalid/custom/update-manifest.json")
        )
        .expect("valid https override"),
        "https://mirror.example.invalid/custom/update-manifest.json"
    );

    // Reject HTTP, userinfo, invalid port, query/fragment base URL.
    assert!(matches!(
        resolve_manifest_url(
            base,
            UpdateChannel::Stable,
            Some("http://mirror.example.invalid/update-manifest.json")
        ),
        Err(UpdateManifestError::InvalidUrl(_))
    ));
    assert!(matches!(
        resolve_manifest_url(
            base,
            UpdateChannel::Stable,
            Some("https://user:pass@mirror.example.invalid/update-manifest.json")
        ),
        Err(UpdateManifestError::InvalidUrl(_))
    ));
    assert!(matches!(
        resolve_manifest_url(
            "https://example.invalid/releases?foo=bar",
            UpdateChannel::Stable,
            None
        ),
        Err(UpdateManifestError::InvalidUrl(_))
    ));
    assert!(matches!(
        resolve_manifest_url(
            "https://example.invalid:0/releases",
            UpdateChannel::Stable,
            None
        ),
        Err(UpdateManifestError::InvalidUrl(_))
    ));
}

#[test]
fn evaluate_update_handles_upgrade_downgrade_min_supported_and_channel_mismatch() {
    let raw = load_update_fixture("manifest.sample.json");
    let manifest = parse_and_validate_update_manifest_json(&raw).expect("valid sample manifest");

    // Upgrade available (exact arch match).
    let upgrade = evaluate_update(
        &manifest,
        "0.1.5",
        UpdateChannel::Stable,
        UpdatePlatform::Windows,
        UpdateArch::X64,
    )
    .expect("evaluate upgrade");
    assert_eq!(upgrade.outcome, UpdateCheckOutcome::UpdateAvailable);
    assert!(!upgrade.below_min_supported);
    assert_eq!(
        upgrade.selected_artifact.as_ref().map(|a| a.format),
        Some(UpdateFormat::Zip)
    );

    // Exact version is up-to-date.
    let same = evaluate_update(
        &manifest,
        "0.2.0",
        UpdateChannel::Stable,
        UpdatePlatform::Windows,
        UpdateArch::X64,
    )
    .expect("evaluate same");
    assert_eq!(same.outcome, UpdateCheckOutcome::UpToDate);
    assert!(same.selected_artifact.is_none());

    // Newer local version (downgrade) is NEVER reported as UpdateAvailable.
    let downgrade = evaluate_update(
        &manifest,
        "0.3.0-alpha.1",
        UpdateChannel::Stable,
        UpdatePlatform::Macos,
        UpdateArch::Arm64,
    )
    .expect("evaluate downgrade");
    assert_eq!(downgrade.outcome, UpdateCheckOutcome::UpToDate);
    assert!(!downgrade.below_min_supported);
    assert!(downgrade.selected_artifact.is_none());

    // Below min_supported_version is flagged explicitly.
    let old = evaluate_update(
        &manifest,
        "0.0.9",
        UpdateChannel::Stable,
        UpdatePlatform::Macos,
        UpdateArch::Arm64,
    )
    .expect("evaluate below min supported");
    assert_eq!(old.outcome, UpdateCheckOutcome::BelowMinSupported);
    assert!(old.below_min_supported);
    assert_eq!(
        old.selected_artifact.as_ref().map(|a| a.arch),
        Some(UpdateArch::Universal)
    );

    // Channel mismatch.
    let mismatch = evaluate_update(
        &manifest,
        "0.1.5",
        UpdateChannel::Preview,
        UpdatePlatform::Linux,
        UpdateArch::X64,
    )
    .expect("evaluate channel mismatch");
    assert_eq!(mismatch.outcome, UpdateCheckOutcome::ChannelMismatch);
    assert!(mismatch.selected_artifact.is_none());

    // No artifact for target arch when no universal/noarch fallback exists.
    let missing_arch = evaluate_update(
        &manifest,
        "0.1.5",
        UpdateChannel::Stable,
        UpdatePlatform::Linux,
        UpdateArch::Arm64,
    )
    .expect("evaluate missing target arch");
    assert_eq!(
        missing_arch.outcome,
        UpdateCheckOutcome::NoArtifactForTarget
    );
    assert!(missing_arch.selected_artifact.is_none());

    // Web falls back to noarch.
    let web = evaluate_update(
        &manifest,
        "0.1.5",
        UpdateChannel::Stable,
        UpdatePlatform::Web,
        UpdateArch::X64,
    )
    .expect("evaluate web noarch fallback");
    assert_eq!(web.outcome, UpdateCheckOutcome::UpdateAvailable);
    assert_eq!(
        web.selected_artifact.as_ref().map(|a| a.arch),
        Some(UpdateArch::Noarch)
    );
}

#[test]
fn verify_artifact_bytes_and_file_enforce_size_sha256_and_no_symlinks() {
    let payload = b"synthetic-mumbo-update-payload-v0.2.0";
    let digest = sha256_hex(payload);
    let size = payload.len() as u64;

    assert!(verify_artifact_bytes(payload, size, &digest).is_ok());
    assert_eq!(
        verify_artifact_bytes(payload, size + 1, &digest),
        Err(UpdateManifestError::SizeMismatch)
    );
    let wrong_digest = "0".repeat(64);
    assert_eq!(
        verify_artifact_bytes(payload, size, &wrong_digest),
        Err(UpdateManifestError::ChecksumMismatch)
    );
    assert!(matches!(
        verify_artifact_bytes(payload, 0, &digest),
        Err(UpdateManifestError::InvalidSize(_))
    ));
    assert!(matches!(
        verify_artifact_bytes(payload, MAX_UPDATE_ARTIFACT_BYTES + 1, &digest),
        Err(UpdateManifestError::InvalidSize(_))
    ));
    assert!(matches!(
        verify_artifact_bytes(payload, size, &digest.to_uppercase()),
        Err(UpdateManifestError::InvalidChecksum(_))
    ));

    let temp = TempDir::new("verify");
    let file_path = temp.path().join("mumbo-update.tar.gz");
    fs::write(&file_path, payload).expect("write artifact file");

    assert!(verify_artifact_file(&file_path, size, &digest).is_ok());
    assert_eq!(
        verify_artifact_file(&file_path, size + 1, &digest),
        Err(UpdateManifestError::SizeMismatch)
    );
    assert_eq!(
        verify_artifact_file(&file_path, size, &wrong_digest),
        Err(UpdateManifestError::ChecksumMismatch)
    );
    assert_eq!(
        verify_artifact_file(&temp.path().join("missing.tar.gz"), size, &digest),
        Err(UpdateManifestError::NotFound)
    );
    assert!(matches!(
        verify_artifact_file(temp.path(), size, &digest),
        Err(UpdateManifestError::IoError(_))
    ));

    #[cfg(unix)]
    {
        let link_path = temp.path().join("mumbo-symlink.tar.gz");
        std::os::unix::fs::symlink(&file_path, &link_path).expect("create symlink");
        assert_eq!(
            verify_artifact_file(&link_path, size, &digest),
            Err(UpdateManifestError::PathTraversal)
        );
    }
}

#[cfg(feature = "ffi")]
mod ffi_tests {
    use super::*;
    use mumbo_core::ffi::{
        mumbo_core_free_string, mumbo_core_update_check_json, mumbo_core_update_compare_semver,
        mumbo_core_update_resolve_manifest_url, mumbo_core_update_validate_url,
        mumbo_core_update_verify_artifact_file, MUMBO_CORE_ERR_CHECKSUM,
        MUMBO_CORE_ERR_INVALID_INPUT, MUMBO_CORE_ERR_NOT_FOUND, MUMBO_CORE_ERR_NULL, MUMBO_CORE_OK,
    };
    use std::ffi::{CStr, CString};

    unsafe fn take_rust_string(ptr: *mut std::os::raw::c_char) -> String {
        assert!(!ptr.is_null(), "expected non-null C string from FFI");
        let s = CStr::from_ptr(ptr)
            .to_str()
            .expect("FFI string must be valid UTF-8")
            .to_owned();
        mumbo_core_free_string(ptr);
        s
    }

    #[test]
    fn ffi_update_round_trips_and_null_safety() {
        let raw_manifest = load_update_fixture("manifest.sample.json");
        let c_manifest = CString::new(raw_manifest).expect("manifest CString");
        let c_current = CString::new("0.1.0").expect("current CString");
        let c_channel = CString::new("stable").expect("channel CString");
        let c_platform = CString::new("macos").expect("platform CString");
        let c_arch = CString::new("arm64").expect("arch CString");

        unsafe {
            // Null safety on update_check_json.
            assert!(mumbo_core_update_check_json(
                std::ptr::null(),
                c_current.as_ptr(),
                c_channel.as_ptr(),
                c_platform.as_ptr(),
                c_arch.as_ptr()
            )
            .is_null());

            let json_ptr = mumbo_core_update_check_json(
                c_manifest.as_ptr(),
                c_current.as_ptr(),
                c_channel.as_ptr(),
                c_platform.as_ptr(),
                c_arch.as_ptr(),
            );
            let json_str = take_rust_string(json_ptr);
            let parsed: UpdateCheckResult =
                serde_json::from_str(&json_str).expect("deserialize UpdateCheckResult");
            assert_eq!(parsed.outcome, UpdateCheckOutcome::UpdateAvailable);
            assert_eq!(
                parsed.selected_artifact.as_ref().map(|a| a.arch),
                Some(UpdateArch::Universal)
            );

            // SemVer compare.
            let mut cmp: i32 = 99;
            assert_eq!(
                mumbo_core_update_compare_semver(std::ptr::null(), c_current.as_ptr(), &mut cmp),
                MUMBO_CORE_ERR_NULL
            );
            let c_lhs = CString::new("1.0.0-beta.2").unwrap();
            let c_rhs = CString::new("1.0.0-beta.11").unwrap();
            assert_eq!(
                mumbo_core_update_compare_semver(c_lhs.as_ptr(), c_rhs.as_ptr(), &mut cmp),
                MUMBO_CORE_OK
            );
            assert_eq!(cmp, -1);

            let c_b1 = CString::new("1.0.0+build.1").unwrap();
            let c_b2 = CString::new("1.0.0+build.2").unwrap();
            assert_eq!(
                mumbo_core_update_compare_semver(c_b1.as_ptr(), c_b2.as_ptr(), &mut cmp),
                MUMBO_CORE_OK
            );
            assert_eq!(cmp, 0);

            let c_v = CString::new("v1.0.0").unwrap();
            assert_eq!(
                mumbo_core_update_compare_semver(c_v.as_ptr(), c_b1.as_ptr(), &mut cmp),
                MUMBO_CORE_ERR_INVALID_INPUT
            );

            // URL validation.
            assert_eq!(
                mumbo_core_update_validate_url(std::ptr::null()),
                MUMBO_CORE_ERR_NULL
            );
            let c_ok_url = CString::new("https://example.invalid/update-manifest.json").unwrap();
            let c_http_url = CString::new("http://example.invalid/update-manifest.json").unwrap();
            let c_userinfo_url =
                CString::new("https://user:pass@example.invalid/update-manifest.json").unwrap();
            assert_eq!(
                mumbo_core_update_validate_url(c_ok_url.as_ptr()),
                MUMBO_CORE_OK
            );
            assert_eq!(
                mumbo_core_update_validate_url(c_http_url.as_ptr()),
                MUMBO_CORE_ERR_INVALID_INPUT
            );
            assert_eq!(
                mumbo_core_update_validate_url(c_userinfo_url.as_ptr()),
                MUMBO_CORE_ERR_INVALID_INPUT
            );

            // Resolve manifest URL.
            let c_base = CString::new("https://example.invalid/releases/").unwrap();
            assert!(mumbo_core_update_resolve_manifest_url(
                std::ptr::null(),
                c_channel.as_ptr(),
                std::ptr::null()
            )
            .is_null());
            let resolved_default = take_rust_string(mumbo_core_update_resolve_manifest_url(
                c_base.as_ptr(),
                c_channel.as_ptr(),
                std::ptr::null(),
            ));
            assert_eq!(
                resolved_default,
                "https://example.invalid/releases/stable/update-manifest.json"
            );
            let c_override = CString::new("https://mirror.example.invalid/feed.json").unwrap();
            let resolved_override = take_rust_string(mumbo_core_update_resolve_manifest_url(
                c_base.as_ptr(),
                c_channel.as_ptr(),
                c_override.as_ptr(),
            ));
            assert_eq!(
                resolved_override,
                "https://mirror.example.invalid/feed.json"
            );
            assert!(mumbo_core_update_resolve_manifest_url(
                c_base.as_ptr(),
                c_channel.as_ptr(),
                c_http_url.as_ptr()
            )
            .is_null());

            // Verify artifact file.
            let temp = TempDir::new("ffi_verify");
            let payload = b"ffi-artifact-bytes";
            let digest = sha256_hex(payload);
            let artifact_path = temp.path().join("artifact.zip");
            fs::write(&artifact_path, payload).expect("write ffi artifact");

            let c_path = CString::new(artifact_path.to_str().unwrap()).unwrap();
            let c_digest = CString::new(digest).unwrap();
            let c_bad_digest = CString::new("f".repeat(64)).unwrap();
            let c_missing =
                CString::new(temp.path().join("missing.zip").to_str().unwrap()).unwrap();

            assert_eq!(
                mumbo_core_update_verify_artifact_file(
                    std::ptr::null(),
                    payload.len() as u64,
                    c_digest.as_ptr()
                ),
                MUMBO_CORE_ERR_NULL
            );
            assert_eq!(
                mumbo_core_update_verify_artifact_file(
                    c_path.as_ptr(),
                    payload.len() as u64,
                    c_digest.as_ptr()
                ),
                MUMBO_CORE_OK
            );
            assert_eq!(
                mumbo_core_update_verify_artifact_file(
                    c_path.as_ptr(),
                    (payload.len() + 1) as u64,
                    c_digest.as_ptr()
                ),
                MUMBO_CORE_ERR_CHECKSUM
            );
            assert_eq!(
                mumbo_core_update_verify_artifact_file(
                    c_path.as_ptr(),
                    payload.len() as u64,
                    c_bad_digest.as_ptr()
                ),
                MUMBO_CORE_ERR_CHECKSUM
            );
            assert_eq!(
                mumbo_core_update_verify_artifact_file(
                    c_missing.as_ptr(),
                    payload.len() as u64,
                    c_digest.as_ptr()
                ),
                MUMBO_CORE_ERR_NOT_FOUND
            );
            #[cfg(unix)]
            {
                let link_path = temp.path().join("link.zip");
                std::os::unix::fs::symlink(&artifact_path, &link_path).unwrap();
                let c_link = CString::new(link_path.to_str().unwrap()).unwrap();
                assert_eq!(
                    mumbo_core_update_verify_artifact_file(
                        c_link.as_ptr(),
                        payload.len() as u64,
                        c_digest.as_ptr()
                    ),
                    MUMBO_CORE_ERR_INVALID_INPUT
                );
            }

            // Freeing NULL is a safe no-op.
            mumbo_core_free_string(std::ptr::null_mut());
        }
    }
}
