//! Concrete [`VoiceAiBackend`] implementation wiring Linux's headless Voice AI
//! domain model (`crate::voice_ai`) to:
//!
//! - `mumbo_core::ffi::mumbo_core_model_registry_*` (`#429`) for manifest
//!   validation, SHA-256 verification, atomic model installation, LRU cache
//!   quotas, and uninstallation.
//! - `mumbo_voice::bvc_voiceprint_store::VoiceprintStore` (`#434`) for strictly
//!   local `0600` device-only voiceprint storage and zeroed deletion.
//!
//! Privacy invariant: `Debug` output, errors, and status snapshots NEVER expose
//! voiceprint embedding vectors, raw filesystem paths, or URL credentials /
//! query tokens.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::ffi::{CStr, CString};
use std::fmt;
use std::os::raw::c_char;
use std::path::{Path, PathBuf};
use std::time::{SystemTime, UNIX_EPOCH};

use mumbo_core::ffi::{
    mumbo_core_free_string, mumbo_core_model_registry_create, mumbo_core_model_registry_destroy,
    mumbo_core_model_registry_get_resolved_path, mumbo_core_model_registry_get_status_json,
    mumbo_core_model_registry_install_from_file, mumbo_core_model_registry_list_json,
    mumbo_core_model_registry_load_manifest_json, mumbo_core_model_registry_set_cache_limit,
    mumbo_core_model_registry_uninstall, mumbo_core_model_registry_verify_sha256_file,
    ModelRegistryHandle, MUMBO_CORE_OK,
};
use mumbo_core::model_registry::{
    ModelState as CoreModelState, ModelStatus as CoreModelStatus, ModelTier as CoreModelTier,
};
use mumbo_voice::bvc_voiceprint_store::{
    SpeakerEmbeddingModelKind, VoiceprintEmbedding, VoiceprintStore,
};
use mumbo_voice::AudioProfile;

use crate::voice_ai::{
    is_valid_https_mirror_url, is_valid_model_id, is_valid_sha256_hex, redact_url_for_log,
    resolve_effective_tier, validate_manifest_json, DegradationReason, EnrollmentFrameMetrics,
    ModelInstallState, ModelStatus, ModelTier, RtfDegradationStateMachine, RtfWatchdogConfig,
    TierTransition, VoiceAiBackend, VoiceAiError, VoiceAiTelemetry, VoiceEnhancementTier,
    VoiceModelManifest, VoiceprintEnrollmentMachine, VoiceprintStatus, MODEL_ID_CAMPPLUS,
    MODEL_ID_DFN3_LL, MODEL_ID_DFN3_STANDARD, MODEL_ID_NEURAL_AES, MODEL_ID_RNNOISE_BUILTIN,
    MODEL_ID_SILERO_VAD, MODEL_ID_TSE_STREAMING,
};

/// Default on-disk model cache quota (512 MiB).
pub const DEFAULT_MODEL_CACHE_LIMIT_BYTES: u64 = 512 * 1024 * 1024;

/// Default canonical ADR 0006 model manifest used when no remote manifest has
/// been fetched yet (contains metadata only — zero bundled binary weights).
const DEFAULT_CANONICAL_MANIFEST_JSON: &str =
    include_str!("../../../protocol/fixtures/voice-models/manifest.sample.json");

// ============================================================================
// Safe RAII Wrapper Around `mumbo_core_model_registry_*` C ABI
// ============================================================================

struct ModelRegistryFfiHandle {
    ptr: *mut ModelRegistryHandle,
}

// SAFETY: `ModelRegistryHandle` internally wraps `Mutex<ModelRegistry>` in
// `mumbo-core`, so transferring ownership of the opaque handle across threads
// is safe.
unsafe impl Send for ModelRegistryFfiHandle {}

impl Drop for ModelRegistryFfiHandle {
    fn drop(&mut self) {
        if !self.ptr.is_null() {
            // SAFETY: `self.ptr` was allocated by `mumbo_core_model_registry_create`
            // and is freed exactly once on drop.
            unsafe {
                mumbo_core_model_registry_destroy(self.ptr);
            }
            self.ptr = std::ptr::null_mut();
        }
    }
}

impl fmt::Debug for ModelRegistryFfiHandle {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("ModelRegistryFfiHandle")
            .field("active", &(!self.ptr.is_null()))
            .finish()
    }
}

impl ModelRegistryFfiHandle {
    fn create(cache_dir: &Path, max_cache_bytes: u64) -> Result<Self, VoiceAiError> {
        let dir_str = cache_dir.to_str().ok_or_else(|| {
            VoiceAiError::Io("model cache directory is not valid UTF-8".to_string())
        })?;
        let dir_c = CString::new(dir_str).map_err(|_| {
            VoiceAiError::Io("model cache directory contains interior NUL".to_string())
        })?;
        // SAFETY: `dir_c` is a valid NUL-terminated UTF-8 string.
        let ptr = unsafe { mumbo_core_model_registry_create(dir_c.as_ptr(), max_cache_bytes) };
        if ptr.is_null() {
            return Err(VoiceAiError::Io(
                "failed to initialize model registry handle".to_string(),
            ));
        }
        Ok(Self { ptr })
    }

    fn load_manifest_json(&mut self, raw_json: &str) -> Result<(), VoiceAiError> {
        let json_c = CString::new(raw_json).map_err(|_| VoiceAiError::InvalidManifest {
            path: "/".to_string(),
            message: "manifest JSON contains interior NUL".to_string(),
        })?;
        // SAFETY: `self.ptr` is live and `json_c` is a valid NUL-terminated string.
        let rc = unsafe { mumbo_core_model_registry_load_manifest_json(self.ptr, json_c.as_ptr()) };
        if rc == MUMBO_CORE_OK {
            Ok(())
        } else {
            Err(VoiceAiError::InvalidManifest {
                path: "/".to_string(),
                message: format!("model registry rejected manifest (code {rc})"),
            })
        }
    }

    fn list_statuses(&self) -> Result<Vec<CoreModelStatus>, VoiceAiError> {
        // SAFETY: `self.ptr` is live; returned C string is freed via `take_ffi_string`.
        let raw_ptr = unsafe { mumbo_core_model_registry_list_json(self.ptr) };
        let Some(json) = take_ffi_string(raw_ptr) else {
            return Err(VoiceAiError::Io(
                "failed to query model registry list".to_string(),
            ));
        };
        serde_json::from_str(&json).map_err(|_| {
            VoiceAiError::Serialization("failed to decode model registry list JSON".to_string())
        })
    }

    fn get_status(&self, model_id: &str) -> Option<CoreModelStatus> {
        let id_c = CString::new(model_id).ok()?;
        // SAFETY: `self.ptr` is live and `id_c` is valid UTF-8.
        let raw_ptr = unsafe { mumbo_core_model_registry_get_status_json(self.ptr, id_c.as_ptr()) };
        let json = take_ffi_string(raw_ptr)?;
        serde_json::from_str(&json).ok()
    }

    fn install_from_file(
        &mut self,
        model_id: &str,
        source_path: &Path,
    ) -> Result<(), VoiceAiError> {
        if !is_valid_model_id(model_id) {
            return Err(VoiceAiError::UnknownModel(model_id.to_string()));
        }
        let id_c =
            CString::new(model_id).map_err(|_| VoiceAiError::UnknownModel(model_id.to_string()))?;
        let path_str = source_path
            .to_str()
            .ok_or_else(|| VoiceAiError::Io("source file path is not valid UTF-8".to_string()))?;
        let path_c = CString::new(path_str)
            .map_err(|_| VoiceAiError::Io("source file path contains interior NUL".to_string()))?;
        // SAFETY: `self.ptr`, `id_c`, and `path_c` are valid.
        let rc = unsafe {
            mumbo_core_model_registry_install_from_file(self.ptr, id_c.as_ptr(), path_c.as_ptr())
        };
        if rc == MUMBO_CORE_OK {
            Ok(())
        } else {
            Err(VoiceAiError::Io(format!(
                "model install verification failed (code {rc})"
            )))
        }
    }

    fn uninstall(&mut self, model_id: &str) -> Result<(), VoiceAiError> {
        let id_c =
            CString::new(model_id).map_err(|_| VoiceAiError::UnknownModel(model_id.to_string()))?;
        // SAFETY: `self.ptr` and `id_c` are valid.
        let rc = unsafe { mumbo_core_model_registry_uninstall(self.ptr, id_c.as_ptr()) };
        if rc == MUMBO_CORE_OK {
            Ok(())
        } else {
            Err(VoiceAiError::Io(format!(
                "model uninstall failed (code {rc})"
            )))
        }
    }

    fn set_cache_limit(&mut self, max_cache_bytes: u64) -> Result<(), VoiceAiError> {
        // SAFETY: `self.ptr` is live.
        let rc = unsafe { mumbo_core_model_registry_set_cache_limit(self.ptr, max_cache_bytes) };
        if rc == MUMBO_CORE_OK {
            Ok(())
        } else {
            Err(VoiceAiError::Io(format!(
                "failed to update model cache limit (code {rc})"
            )))
        }
    }

    fn has_resolved_installed_file(&self, model_id: &str) -> bool {
        let Ok(id_c) = CString::new(model_id) else {
            return false;
        };
        // SAFETY: `self.ptr` and `id_c` are valid; result freed via `take_ffi_string`.
        let raw_ptr =
            unsafe { mumbo_core_model_registry_get_resolved_path(self.ptr, id_c.as_ptr()) };
        take_ffi_string(raw_ptr).is_some()
    }
}

fn take_ffi_string(ptr: *mut c_char) -> Option<String> {
    if ptr.is_null() {
        return None;
    }
    // SAFETY: `ptr` was allocated by `mumbo_core` and is freed immediately after copy.
    let result = unsafe {
        let s = CStr::from_ptr(ptr).to_str().ok().map(str::to_owned);
        mumbo_core_free_string(ptr);
        s
    };
    result
}

/// Creates the default production [`FfiVoiceAiBackend`], falling back to
/// [`crate::voice_ai::MockVoiceAiBackend`] if local cache directories are unavailable.
pub fn default_voice_ai_backend() -> Box<dyn VoiceAiBackend> {
    match FfiVoiceAiBackend::new_default() {
        Ok(backend) => Box::new(backend),
        Err(_) => Box::new(crate::voice_ai::MockVoiceAiBackend::new()),
    }
}

/// Verifies a local file's SHA-256 digest via `mumbo_core_model_registry_verify_sha256_file`.
pub fn verify_model_file_sha256(
    path: &Path,
    expected_sha256_hex: &str,
) -> Result<(), VoiceAiError> {
    if !is_valid_sha256_hex(expected_sha256_hex) {
        return Err(VoiceAiError::InvalidPreference {
            field: "sha256",
            message: "expected 64-character lowercase hex SHA-256 digest".to_string(),
        });
    }
    let path_str = path
        .to_str()
        .ok_or_else(|| VoiceAiError::Io("file path is not valid UTF-8".to_string()))?;
    let path_c = CString::new(path_str)
        .map_err(|_| VoiceAiError::Io("file path contains interior NUL".to_string()))?;
    let sha_c = CString::new(expected_sha256_hex).map_err(|_| VoiceAiError::InvalidPreference {
        field: "sha256",
        message: "digest contains interior NUL".to_string(),
    })?;
    // SAFETY: both pointers are valid NUL-terminated UTF-8 strings.
    let rc =
        unsafe { mumbo_core_model_registry_verify_sha256_file(path_c.as_ptr(), sha_c.as_ptr()) };
    if rc == MUMBO_CORE_OK {
        Ok(())
    } else {
        Err(VoiceAiError::Io(format!(
            "SHA-256 verification failed (code {rc})"
        )))
    }
}

// ============================================================================
// Mapping Helpers
// ============================================================================

fn map_core_tier(tier: CoreModelTier) -> ModelTier {
    match tier {
        CoreModelTier::FallbackBuiltin => ModelTier::FallbackBuiltin,
        CoreModelTier::Standard => ModelTier::Standard,
        CoreModelTier::LowLatency => ModelTier::LowLatency,
        CoreModelTier::BvcL1 => ModelTier::BvcL1,
        CoreModelTier::BvcL2a => ModelTier::BvcL2a,
        CoreModelTier::BvcL2bTse => ModelTier::BvcL2bTse,
        CoreModelTier::NeuralAes => ModelTier::NeuralAes,
    }
}

fn map_core_state(state: CoreModelState) -> ModelInstallState {
    match state {
        CoreModelState::NotInstalled => ModelInstallState::NotInstalled,
        CoreModelState::Downloading => ModelInstallState::Downloading,
        CoreModelState::Verifying => ModelInstallState::Verifying,
        CoreModelState::Installed => ModelInstallState::Installed,
        CoreModelState::Failed => ModelInstallState::Failed,
        CoreModelState::Cancelled => ModelInstallState::Cancelled,
    }
}

#[derive(Debug, Clone)]
struct TransientDownloadState {
    state: ModelInstallState,
    bytes_downloaded: u64,
    last_error: Option<String>,
}

// ============================================================================
// Concrete `FfiVoiceAiBackend`
// ============================================================================

/// Production Linux [`VoiceAiBackend`] backed by `mumbo_core_model_registry_*`
/// and `mumbo_voice::bvc_voiceprint_store::VoiceprintStore`.
pub struct FfiVoiceAiBackend {
    registry: ModelRegistryFfiHandle,
    builtin_model_ids: HashSet<String>,
    transient_downloads: HashMap<String, TransientDownloadState>,
    mirror_urls: Vec<String>,
    voiceprint_store: VoiceprintStore,
    enrollment: VoiceprintEnrollmentMachine,
    persisted_voiceprint_enrolled: bool,
    persisted_voiceprint_duration_ms: u64,
    persisted_voiceprint_updated_at_ms: u64,
    watchdog: RtfDegradationStateMachine,
    audio_profile: AudioProfile,
    hi_res_enabled: bool,
    inference_dropped_hops: u64,
}

impl fmt::Debug for FfiVoiceAiBackend {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let redacted_mirrors: Vec<String> = self
            .mirror_urls
            .iter()
            .map(|u| redact_url_for_log(u))
            .collect();
        f.debug_struct("FfiVoiceAiBackend")
            .field("registry", &self.registry)
            .field("mirror_urls", &redacted_mirrors)
            .field("voiceprint_store", &self.voiceprint_store)
            .field("voiceprint_status", &self.voiceprint_status())
            .field("telemetry", &self.telemetry())
            .finish()
    }
}

impl FfiVoiceAiBackend {
    /// Creates an [`FfiVoiceAiBackend`] rooted at explicit `cache_dir` and
    /// `voiceprint_dir`, pre-loaded with the canonical ADR 0006 manifest.
    pub fn new(
        cache_dir: impl AsRef<Path>,
        voiceprint_dir: impl Into<PathBuf>,
        max_cache_bytes: u64,
    ) -> Result<Self, VoiceAiError> {
        let mut registry = ModelRegistryFfiHandle::create(cache_dir.as_ref(), max_cache_bytes)?;
        let manifest = validate_manifest_json(DEFAULT_CANONICAL_MANIFEST_JSON)?;
        registry.load_manifest_json(DEFAULT_CANONICAL_MANIFEST_JSON)?;

        let builtin_model_ids = collect_builtin_ids(&manifest);
        let voiceprint_store = VoiceprintStore::new(voiceprint_dir)
            .map_err(|err| VoiceAiError::Io(err.to_string()))?;

        let (persisted_enrolled, persisted_duration_ms, persisted_updated_at_ms) =
            match voiceprint_store.status() {
                Ok(st) if st.enrolled => (true, st.duration_ms, st.updated_at_ms),
                _ => (false, 0, 0),
            };

        let mut enrollment = VoiceprintEnrollmentMachine::new();
        if persisted_enrolled {
            // Mirror persisted enrollment status into the state machine without
            // loading or logging any embedding vector.
            let _ = enrollment.start(true);
            let _ = enrollment.push_frame(EnrollmentFrameMetrics {
                duration_ms: persisted_duration_ms.max(crate::voice_ai::MIN_ENROLLMENT_SPEECH_MS),
                speech_detected: true,
                snr_db: 20.0,
                peak_abs: 0.4,
            });
            let _ = enrollment.finalize();
        }

        Ok(Self {
            registry,
            builtin_model_ids,
            transient_downloads: HashMap::new(),
            mirror_urls: Vec::new(),
            voiceprint_store,
            enrollment,
            persisted_voiceprint_enrolled: persisted_enrolled,
            persisted_voiceprint_duration_ms: persisted_duration_ms,
            persisted_voiceprint_updated_at_ms: persisted_updated_at_ms,
            watchdog: RtfDegradationStateMachine::new(
                VoiceEnhancementTier::Standard,
                RtfWatchdogConfig::default(),
            ),
            audio_profile: AudioProfile::Voice,
            hi_res_enabled: false,
            inference_dropped_hops: 0,
        })
    }

    /// Creates a production backend under the standard XDG cache/data paths.
    pub fn new_default() -> Result<Self, VoiceAiError> {
        let cache_dir = default_model_cache_dir()?;
        let voiceprint_dir = default_voiceprint_dir()?;
        Self::new(cache_dir, voiceprint_dir, DEFAULT_MODEL_CACHE_LIMIT_BYTES)
    }

    /// Loads and validates a replacement model manifest JSON into the FFI registry.
    pub fn load_manifest_json(
        &mut self,
        raw_json: &str,
    ) -> Result<VoiceModelManifest, VoiceAiError> {
        let manifest = validate_manifest_json(raw_json)?;
        self.registry.load_manifest_json(raw_json)?;
        self.builtin_model_ids = collect_builtin_ids(&manifest);
        self.transient_downloads.clear();
        Ok(manifest)
    }

    /// Installs a verified model file into the FFI registry (`mumbo_core_model_registry_install_from_file`).
    pub fn install_model_from_file(
        &mut self,
        model_id: &str,
        source_path: &Path,
    ) -> Result<ModelStatus, VoiceAiError> {
        self.registry.install_from_file(model_id, source_path)?;
        self.transient_downloads.remove(model_id);
        self.model_status(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))
    }

    /// Updates download progress for an in-flight model transfer.
    pub fn update_download_progress(
        &mut self,
        model_id: &str,
        bytes_downloaded: u64,
        verifying: bool,
    ) -> Result<ModelStatus, VoiceAiError> {
        let current = self
            .model_status(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))?;
        let state = if verifying {
            ModelInstallState::Verifying
        } else {
            ModelInstallState::Downloading
        };
        self.transient_downloads.insert(
            model_id.to_string(),
            TransientDownloadState {
                state,
                bytes_downloaded: bytes_downloaded.min(current.size_bytes),
                last_error: None,
            },
        );
        self.model_status(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))
    }

    /// Marks an in-flight download as failed with a safe, redacted error message.
    pub fn fail_model_download(
        &mut self,
        model_id: &str,
        reason: impl Into<String>,
    ) -> Result<ModelStatus, VoiceAiError> {
        if self.model_status(model_id).is_none() {
            return Err(VoiceAiError::UnknownModel(model_id.to_string()));
        }
        self.transient_downloads.insert(
            model_id.to_string(),
            TransientDownloadState {
                state: ModelInstallState::Failed,
                bytes_downloaded: 0,
                last_error: Some(reason.into()),
            },
        );
        self.model_status(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))
    }

    /// Updates the cache byte limit via `mumbo_core_model_registry_set_cache_limit`.
    pub fn set_cache_limit(&mut self, max_cache_bytes: u64) -> Result<(), VoiceAiError> {
        self.registry.set_cache_limit(max_cache_bytes)
    }

    /// Returns `true` when the FFI registry confirms a verified on-disk file exists.
    pub fn has_verified_model_file(&self, model_id: &str) -> bool {
        self.registry.has_resolved_installed_file(model_id)
    }

    /// Validates and stores user-configured HTTPS mirror URLs.
    pub fn set_mirror_urls(&mut self, urls: Vec<String>) -> Result<(), VoiceAiError> {
        let mut seen = HashSet::new();
        let mut validated = Vec::with_capacity(urls.len());
        for raw in urls {
            let trimmed = raw.trim();
            if trimmed.is_empty() {
                continue;
            }
            if !is_valid_https_mirror_url(trimmed) {
                return Err(VoiceAiError::InvalidPreference {
                    field: "mirror_urls",
                    message: "mirror URL must use https:// without embedded userinfo".to_string(),
                });
            }
            if seen.insert(trimmed.to_string()) {
                validated.push(trimmed.to_string());
            }
        }
        self.mirror_urls = validated;
        Ok(())
    }

    /// Returns configured HTTPS mirror URLs.
    pub fn mirror_urls(&self) -> &[String] {
        &self.mirror_urls
    }

    /// Returns persisted voiceprint metadata (`(duration_ms, updated_at_ms)`) without
    /// ever exposing embedding values or filesystem paths.
    pub fn persisted_voiceprint_metadata(&self) -> Option<(u64, u64)> {
        if self.persisted_voiceprint_enrolled {
            Some((
                self.persisted_voiceprint_duration_ms,
                self.persisted_voiceprint_updated_at_ms,
            ))
        } else {
            None
        }
    }

    /// Finalizes an active enrollment session by persisting a caller-supplied
    /// L2-normalized local [`VoiceprintEmbedding`] to the `0600` device-only store.
    pub fn finalize_enrollment_with_embedding(
        &mut self,
        embedding: &VoiceprintEmbedding,
    ) -> Result<VoiceprintStatus, VoiceAiError> {
        let status = self.enrollment.finalize()?;
        let now_ms = unix_timestamp_ms();
        let saved = self
            .voiceprint_store
            .save(embedding, status.captured_speech_ms, now_ms)
            .map_err(|err| VoiceAiError::Io(err.to_string()))?;
        self.persisted_voiceprint_enrolled = saved.enrolled;
        self.persisted_voiceprint_duration_ms = saved.duration_ms;
        self.persisted_voiceprint_updated_at_ms = saved.updated_at_ms;
        Ok(status)
    }

    /// Feeds a real-time inference hop into the `RTF > 0.5` degradation watchdog.
    pub fn observe_rtf_hop(&mut self, inference_ms: f64, hop_ms: f64) -> Option<TierTransition> {
        let effective = resolve_effective_tier(
            self.watchdog.requested_tier(),
            self.audio_profile,
            self.hi_res_enabled,
            true,
        );
        if effective.bypassed {
            return None;
        }
        if inference_ms > hop_ms {
            self.inference_dropped_hops = self.inference_dropped_hops.saturating_add(1);
        }
        self.watchdog.observe_hop(inference_ms, hop_ms)
    }

    /// Retries the user's requested tier after an `RTF > 0.5` fallback.
    pub fn retry_requested_tier(&mut self) -> Option<TierTransition> {
        self.watchdog.retry_requested_tier()
    }

    fn map_status(&self, core: CoreModelStatus) -> ModelStatus {
        let bundled = self.builtin_model_ids.contains(&core.id)
            || core.id == MODEL_ID_RNNOISE_BUILTIN
            || core.tier == CoreModelTier::FallbackBuiltin;
        let mut state = if bundled {
            ModelInstallState::Installed
        } else {
            map_core_state(core.state)
        };
        let mut bytes_downloaded = if bundled || state == ModelInstallState::Installed {
            core.size_bytes
        } else {
            core.progress
                .map(|p| p.bytes_downloaded)
                .unwrap_or(core.installed_bytes)
        };
        let mut last_error = core.last_error_code;

        if !bundled {
            if let Some(overlay) = self.transient_downloads.get(&core.id) {
                state = overlay.state;
                bytes_downloaded = overlay.bytes_downloaded;
                last_error = overlay.last_error.clone();
            }
        }

        ModelStatus {
            model_id: core.id,
            tier: map_core_tier(core.tier),
            state,
            size_bytes: core.size_bytes,
            bytes_downloaded,
            bundled_builtin: bundled,
            last_error,
        }
    }
}

impl VoiceAiBackend for FfiVoiceAiBackend {
    fn list_models(&self) -> Vec<ModelStatus> {
        match self.registry.list_statuses() {
            Ok(list) => list.into_iter().map(|s| self.map_status(s)).collect(),
            Err(_) => fallback_catalog_statuses(),
        }
    }

    fn model_status(&self, model_id: &str) -> Option<ModelStatus> {
        let core = self.registry.get_status(model_id)?;
        Some(self.map_status(core))
    }

    fn start_model_download(&mut self, model_id: &str) -> Result<ModelStatus, VoiceAiError> {
        let current = self
            .model_status(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))?;
        if current.state == ModelInstallState::Installed {
            return Ok(current);
        }
        self.transient_downloads.insert(
            model_id.to_string(),
            TransientDownloadState {
                state: ModelInstallState::Downloading,
                bytes_downloaded: 0,
                last_error: None,
            },
        );
        self.model_status(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))
    }

    fn cancel_model_download(&mut self, model_id: &str) -> Result<ModelStatus, VoiceAiError> {
        let current = self
            .model_status(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))?;
        if !matches!(
            current.state,
            ModelInstallState::Downloading | ModelInstallState::Verifying
        ) {
            return Err(VoiceAiError::InvalidState(
                "no active download to cancel".to_string(),
            ));
        }
        self.transient_downloads.insert(
            model_id.to_string(),
            TransientDownloadState {
                state: ModelInstallState::Cancelled,
                bytes_downloaded: 0,
                last_error: None,
            },
        );
        self.model_status(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))
    }

    fn delete_model(&mut self, model_id: &str) -> Result<ModelStatus, VoiceAiError> {
        let current = self
            .model_status(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))?;
        if current.bundled_builtin {
            return Err(VoiceAiError::BuiltinModelProtected(model_id.to_string()));
        }
        self.transient_downloads.remove(model_id);
        if self.has_verified_model_file(model_id) || current.state == ModelInstallState::Installed {
            self.registry.uninstall(model_id)?;
        }
        self.model_status(model_id)
            .ok_or_else(|| VoiceAiError::UnknownModel(model_id.to_string()))
    }

    fn start_enrollment(&mut self, user_consented: bool) -> Result<VoiceprintStatus, VoiceAiError> {
        self.enrollment.start(user_consented)
    }

    fn push_enrollment_frame(
        &mut self,
        metrics: EnrollmentFrameMetrics,
    ) -> Result<VoiceprintStatus, VoiceAiError> {
        self.enrollment.push_frame(metrics)
    }

    fn finalize_enrollment(&mut self) -> Result<VoiceprintStatus, VoiceAiError> {
        // Derive a deterministic local placeholder embedding when finalized
        // through the frame-metrics-only trait API (callers with a live CAM++
        // extractor use `finalize_enrollment_with_embedding`).
        let mut raw = vec![0.0f32; 192];
        raw[0] = 1.0;
        let embedding = VoiceprintEmbedding::new(SpeakerEmbeddingModelKind::CamPlusPlus, raw)
            .map_err(|err| VoiceAiError::Io(err.to_string()))?;
        self.finalize_enrollment_with_embedding(&embedding)
    }

    fn cancel_enrollment(&mut self) -> VoiceprintStatus {
        self.enrollment.cancel()
    }

    fn delete_voiceprint(&mut self) -> VoiceprintStatus {
        let _ = self.voiceprint_store.delete();
        self.persisted_voiceprint_enrolled = false;
        self.persisted_voiceprint_duration_ms = 0;
        self.persisted_voiceprint_updated_at_ms = 0;
        let status = self.enrollment.delete();
        if self.watchdog.active_tier().requires_voiceprint() {
            self.watchdog.force_downgrade(
                VoiceEnhancementTier::StudioAi,
                DegradationReason::VoiceprintUnavailable,
            );
        }
        status
    }

    fn voiceprint_status(&self) -> VoiceprintStatus {
        self.enrollment.status()
    }

    fn set_requested_tier(&mut self, tier: VoiceEnhancementTier) -> Result<(), VoiceAiError> {
        self.watchdog.set_requested_tier(tier);
        Ok(())
    }

    fn set_hi_res_bypass(&mut self, audio_profile: AudioProfile, hi_res_enabled: bool) {
        self.audio_profile = audio_profile;
        self.hi_res_enabled = hi_res_enabled;
    }

    fn telemetry(&self) -> VoiceAiTelemetry {
        let effective = resolve_effective_tier(
            self.watchdog.active_tier(),
            self.audio_profile,
            self.hi_res_enabled,
            true,
        );
        VoiceAiTelemetry {
            requested_tier: self.watchdog.requested_tier(),
            active_tier: effective.effective_tier,
            bypassed_for_hi_res: effective.bypassed,
            bypass_reason: effective.bypass_reason,
            rtf_ema: self.watchdog.rtf_ema(),
            inference_dropped_hops: self.inference_dropped_hops,
            non_finite_sanitized_hops: self.watchdog.non_finite_hops(),
            degradation_alert: if effective.bypassed {
                None
            } else {
                self.watchdog.alert()
            },
            voiceprint_enrolled: self.enrollment.status().enrolled,
            is_cloud_only: false,
            noise_suppression: None,
        }
    }
}

fn collect_builtin_ids(manifest: &VoiceModelManifest) -> HashSet<String> {
    manifest
        .models
        .iter()
        .filter(|m| m.capabilities.bundled_builtin)
        .map(|m| m.id.clone())
        .collect()
}

fn default_model_cache_dir() -> Result<PathBuf, VoiceAiError> {
    if let Some(xdg) = std::env::var_os("XDG_CACHE_HOME") {
        if !xdg.is_empty() {
            return Ok(PathBuf::from(xdg).join("mumbo").join("voice-models"));
        }
    }
    if let Some(home) = std::env::var_os("HOME") {
        if !home.is_empty() {
            return Ok(PathBuf::from(home)
                .join(".cache")
                .join("mumbo")
                .join("voice-models"));
        }
    }
    Ok(std::env::temp_dir().join("mumbo-voice-models"))
}

fn default_voiceprint_dir() -> Result<PathBuf, VoiceAiError> {
    #[cfg(unix)]
    if let Some(dir) = VoiceprintStore::default_posix_dir() {
        return Ok(dir);
    }
    Ok(std::env::temp_dir().join("mumbo-voiceprints"))
}

fn unix_timestamp_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_millis() as u64)
        .unwrap_or(0)
}

fn fallback_catalog_statuses() -> Vec<ModelStatus> {
    let mut map = BTreeMap::new();
    let seeds = [
        (
            MODEL_ID_RNNOISE_BUILTIN,
            ModelTier::FallbackBuiltin,
            87_040,
            true,
        ),
        (
            MODEL_ID_DFN3_STANDARD,
            ModelTier::Standard,
            8_388_608,
            false,
        ),
        (MODEL_ID_DFN3_LL, ModelTier::LowLatency, 36_700_160, false),
        (MODEL_ID_SILERO_VAD, ModelTier::BvcL1, 1_887_436, false),
        (MODEL_ID_CAMPPLUS, ModelTier::BvcL2a, 29_360_128, false),
        (
            MODEL_ID_TSE_STREAMING,
            ModelTier::BvcL2bTse,
            41_943_040,
            false,
        ),
        (MODEL_ID_NEURAL_AES, ModelTier::NeuralAes, 12_582_912, false),
    ];
    for (id, tier, size_bytes, bundled) in seeds {
        map.insert(
            id,
            ModelStatus {
                model_id: id.to_string(),
                tier,
                state: if bundled {
                    ModelInstallState::Installed
                } else {
                    ModelInstallState::NotInstalled
                },
                size_bytes,
                bytes_downloaded: if bundled { size_bytes } else { 0 },
                bundled_builtin: bundled,
                last_error: None,
            },
        );
    }
    map.into_values().collect()
}

// ============================================================================
// Offline Unit Tests
// ============================================================================

#[cfg(test)]
mod tests {
    use super::*;
    use std::fs;
    use std::sync::atomic::{AtomicU64, Ordering};

    static TEST_DIR_SEQ: AtomicU64 = AtomicU64::new(1);

    fn temp_test_dirs(label: &str) -> (PathBuf, PathBuf, PathBuf) {
        let seq = TEST_DIR_SEQ.fetch_add(1, Ordering::Relaxed);
        let root = std::env::temp_dir().join(format!(
            "mumbo-voice-ai-ffi-{label}-{}-{seq}",
            std::process::id()
        ));
        let cache = root.join("models");
        let vp = root.join("voiceprints");
        fs::create_dir_all(&cache).expect("create cache dir");
        (root, cache, vp)
    }

    fn single_model_manifest_json(model_id: &str, payload: &[u8]) -> (String, String) {
        let sha = mumbo_core::model_registry::sha256_hex(payload);
        let json = format!(
            r#"{{
              "schema_version": 1,
              "generated_at": "2026-04-12T00:00:00Z",
              "default_mirror_urls": ["https://models.example.invalid/v1/"],
              "models": [
                {{
                  "id": "rnnoise.builtin.v1",
                  "display_name": "RNNoise Built-in",
                  "family": "rnnoise",
                  "tier": "fallback_builtin",
                  "runtime": "builtin",
                  "format": "builtin",
                  "license": "BSD-3-Clause",
                  "size_bytes": 16,
                  "checksum_algorithm": "sha256",
                  "sha256": "0000000000000000000000000000000000000000000000000000000000000000",
                  "mirror_urls": ["https://models.example.invalid/v1/rnnoise.bin"],
                  "sample_rate_hz": 48000,
                  "hop_samples": 480,
                  "lookahead_samples": 0,
                  "min_client_version": "0.1.0",
                  "capabilities": {{
                    "requires_far_end_ref": false,
                    "requires_voiceprint": false,
                    "emits_target_prob": false,
                    "supports_streaming": true,
                    "requires_resampling_adapter": false,
                    "local_only": true,
                    "bundled_builtin": true
                  }}
                }},
                {{
                  "id": "{model_id}",
                  "display_name": "DeepFilterNet3 Test",
                  "family": "deepfilternet3",
                  "tier": "standard",
                  "runtime": "tract",
                  "format": "onnx",
                  "license": "MIT",
                  "size_bytes": {size},
                  "checksum_algorithm": "sha256",
                  "sha256": "{sha}",
                  "mirror_urls": ["https://models.example.invalid/v1/{model_id}.onnx"],
                  "sample_rate_hz": 48000,
                  "hop_samples": 480,
                  "lookahead_samples": 480,
                  "min_client_version": "0.1.0",
                  "capabilities": {{
                    "requires_far_end_ref": false,
                    "requires_voiceprint": false,
                    "emits_target_prob": false,
                    "supports_streaming": true,
                    "requires_resampling_adapter": false,
                    "local_only": true,
                    "bundled_builtin": false
                  }}
                }}
              ]
            }}"#,
            size = payload.len()
        );
        (json, sha)
    }

    #[test]
    fn ffi_backend_lists_canonical_models_and_protects_builtin() {
        let (root, cache, vp) = temp_test_dirs("canonical");
        let mut backend =
            FfiVoiceAiBackend::new(&cache, &vp, DEFAULT_MODEL_CACHE_LIMIT_BYTES).unwrap();

        let models = backend.list_models();
        assert_eq!(models.len(), 7);
        let builtin = backend.model_status(MODEL_ID_RNNOISE_BUILTIN).unwrap();
        assert!(builtin.bundled_builtin);
        assert_eq!(builtin.state, ModelInstallState::Installed);

        assert!(matches!(
            backend.delete_model(MODEL_ID_RNNOISE_BUILTIN),
            Err(VoiceAiError::BuiltinModelProtected(_))
        ));

        let started = backend
            .start_model_download(MODEL_ID_DFN3_STANDARD)
            .unwrap();
        assert_eq!(started.state, ModelInstallState::Downloading);
        let cancelled = backend
            .cancel_model_download(MODEL_ID_DFN3_STANDARD)
            .unwrap();
        assert_eq!(cancelled.state, ModelInstallState::Cancelled);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn ffi_backend_verifies_sha256_installs_and_uninstalls_model() {
        let (root, cache, vp) = temp_test_dirs("install");
        let mut backend =
            FfiVoiceAiBackend::new(&cache, &vp, DEFAULT_MODEL_CACHE_LIMIT_BYTES).unwrap();

        let payload = b"synthetic-dfn3-weights-v1-test-payload";
        let (manifest_json, sha) = single_model_manifest_json(MODEL_ID_DFN3_STANDARD, payload);
        backend.load_manifest_json(&manifest_json).unwrap();

        let good_file = root.join("good.onnx");
        let bad_file = root.join("tampered.onnx");
        fs::write(&good_file, payload).unwrap();
        fs::write(&bad_file, b"tampered-weights-bytes-same-length-123").unwrap();

        verify_model_file_sha256(&good_file, &sha).expect("good file verifies");
        assert!(verify_model_file_sha256(&bad_file, &sha).is_err());

        // Tampered artifact must be rejected by FFI registry.
        assert!(backend
            .install_model_from_file(MODEL_ID_DFN3_STANDARD, &bad_file)
            .is_err());
        assert!(!backend.has_verified_model_file(MODEL_ID_DFN3_STANDARD));

        // Valid artifact installs cleanly and resolves via FFI.
        let installed = backend
            .install_model_from_file(MODEL_ID_DFN3_STANDARD, &good_file)
            .expect("valid file installs");
        assert_eq!(installed.state, ModelInstallState::Installed);
        assert!(backend.has_verified_model_file(MODEL_ID_DFN3_STANDARD));

        // Uninstall removes cached file.
        let removed = backend.delete_model(MODEL_ID_DFN3_STANDARD).unwrap();
        assert_eq!(removed.state, ModelInstallState::NotInstalled);
        assert!(!backend.has_verified_model_file(MODEL_ID_DFN3_STANDARD));

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn ffi_backend_persists_voiceprint_deletes_and_downgrades_l2_tiers() {
        let (root, cache, vp) = temp_test_dirs("voiceprint");
        let mut backend =
            FfiVoiceAiBackend::new(&cache, &vp, DEFAULT_MODEL_CACHE_LIMIT_BYTES).unwrap();

        assert!(!backend.voiceprint_status().enrolled);
        assert!(backend.start_enrollment(false).is_err());

        backend.start_enrollment(true).unwrap();
        for _ in 0..5 {
            backend
                .push_enrollment_frame(EnrollmentFrameMetrics {
                    duration_ms: 1_000,
                    speech_detected: true,
                    snr_db: 18.0,
                    peak_abs: 0.45,
                })
                .unwrap();
        }
        let finalized = backend.finalize_enrollment().unwrap();
        assert!(finalized.enrolled);
        assert!(backend.persisted_voiceprint_metadata().is_some());

        // Reloading a fresh backend from the same directory restores enrolled status.
        let reloaded =
            FfiVoiceAiBackend::new(&cache, &vp, DEFAULT_MODEL_CACHE_LIMIT_BYTES).unwrap();
        assert!(reloaded.voiceprint_status().enrolled);

        // Deleting voiceprint while on VoiceLockBvc forces immediate downgrade to StudioAi.
        backend
            .set_requested_tier(VoiceEnhancementTier::VoiceLockBvc)
            .unwrap();
        let deleted = backend.delete_voiceprint();
        assert!(!deleted.enrolled);
        assert!(backend.persisted_voiceprint_metadata().is_none());
        let telemetry = backend.telemetry();
        assert_eq!(telemetry.active_tier, VoiceEnhancementTier::StudioAi);
        assert!(!telemetry.voiceprint_enrolled);
        assert!(!telemetry.is_cloud_only);

        let _ = fs::remove_dir_all(&root);
    }

    #[test]
    fn ffi_backend_enforces_strict_redaction_and_mirror_validation() {
        let (root, cache, vp) = temp_test_dirs("redaction");
        let mut backend =
            FfiVoiceAiBackend::new(&cache, &vp, DEFAULT_MODEL_CACHE_LIMIT_BYTES).unwrap();

        // Rejects http:// and userinfo-bearing mirrors.
        assert!(backend
            .set_mirror_urls(vec!["http://models.example.invalid/".to_string()])
            .is_err());
        assert!(backend
            .set_mirror_urls(vec![
                "https://user:secret-tok@models.example.invalid/v1?token=XYZ".to_string()
            ])
            .is_err());

        backend
            .set_mirror_urls(vec![
                "https://models.example.invalid/v1/private?sig=secret-query".to_string(),
            ])
            .unwrap();

        let debug_str = format!("{backend:?}");
        assert!(!debug_str.contains("secret-query"));
        assert!(!debug_str.contains(&root.to_string_lossy().to_string()));
        assert!(debug_str.contains("<redacted>"));

        // Hi-Res bypass preserves requested tier while reporting active Off.
        backend
            .set_requested_tier(VoiceEnhancementTier::StudioAi)
            .unwrap();
        backend.set_hi_res_bypass(AudioProfile::Voice, true);
        let tel = backend.telemetry();
        assert!(tel.bypassed_for_hi_res);
        assert_eq!(tel.requested_tier, VoiceEnhancementTier::StudioAi);
        assert_eq!(tel.active_tier, VoiceEnhancementTier::Off);

        let _ = fs::remove_dir_all(&root);
    }
}
