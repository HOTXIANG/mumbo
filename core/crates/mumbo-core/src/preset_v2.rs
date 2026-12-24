//! Cross-platform Preset v2 schema DTOs, parameter validation, graceful
//! degradation helpers, and read-only legacy v1 `.mumbletrackpreset` importer.
//!
//! Aligned with `protocol/preset-v2.schema.json`, `protocol/openapi.yaml`,
//! `docs/adr/0005-per-remote-audio-dsp-and-sidechain.md`, and
//! `clients/apple/Sources/MumboCore/AudioPluginPresets.swift`.

use std::collections::{BTreeMap, HashMap, HashSet};
use std::fmt;

use serde::{Deserialize, Serialize};

/// Canonical Preset v2 schema version number.
pub const PRESET_V2_SCHEMA_VERSION: u32 = 2;
/// Minimum allowed insert slot count.
pub const PRESET_MIN_SLOT_COUNT: usize = 1;
/// Maximum allowed insert slot count.
pub const PRESET_MAX_SLOT_COUNT: usize = 100;
/// Maximum allowed send routes in a Preset v2 document.
pub const PRESET_MAX_ROUTE_COUNT: usize = 256;
/// Minimum/maximum per-node stage gain.
pub const PRESET_MIN_STAGE_GAIN: f32 = 0.0;
pub const PRESET_MAX_STAGE_GAIN: f32 = 4.0;
/// Minimum/maximum per-node wet/dry mix.
pub const PRESET_MIN_MIX: f32 = 0.0;
pub const PRESET_MAX_MIX: f32 = 1.0;
/// Minimum/maximum route send gain.
pub const PRESET_MIN_SEND_GAIN: f32 = 0.0;
pub const PRESET_MAX_SEND_GAIN: f32 = 2.0;

/// Canonical fixed track keys.
pub const TRACK_KEY_INPUT: &str = "input";
pub const TRACK_KEY_SIDETONE: &str = "sidetone";
pub const TRACK_KEY_MASTER_BUS_1: &str = "masterBus1";
pub const TRACK_KEY_MASTER_BUS_2: &str = "masterBus2";
pub const TRACK_KEY_LEGACY_MASTER_BUS: &str = "masterBus";
pub const TRACK_KEY_REMOTE_PREFIX: &str = "remote:";

/// Validation or import error for Preset v2 documents.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PresetV2Error {
    pub field: String,
    pub message: String,
}

impl PresetV2Error {
    fn new(field: impl Into<String>, message: impl Into<String>) -> Self {
        Self {
            field: field.into(),
            message: message.into(),
        }
    }
}

impl fmt::Display for PresetV2Error {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        write!(f, "{}: {}", self.field, self.message)
    }
}

impl std::error::Error for PresetV2Error {}

/// Canonical track key migration (`"masterBus"` -> `"masterBus1"`).
pub fn migrate_track_key(raw: &str) -> String {
    if raw == TRACK_KEY_LEGACY_MASTER_BUS {
        TRACK_KEY_MASTER_BUS_1.to_string()
    } else {
        raw.to_string()
    }
}

/// Returns `true` when `key` is a valid canonical track key.
pub fn is_valid_track_key(key: &str) -> bool {
    match key {
        TRACK_KEY_INPUT | TRACK_KEY_SIDETONE | TRACK_KEY_MASTER_BUS_1 | TRACK_KEY_MASTER_BUS_2 => {
            true
        }
        other => other
            .strip_prefix(TRACK_KEY_REMOTE_PREFIX)
            .is_some_and(|id| !id.is_empty() && !id.chars().any(char::is_whitespace)),
    }
}

/// Returns `true` if the canonical track key refers to a per-remote participant track.
pub fn is_remote_track_key(key: &str) -> bool {
    key.strip_prefix(TRACK_KEY_REMOTE_PREFIX)
        .is_some_and(|id| !id.is_empty())
}

/// Returns `true` if the canonical track key is permitted to emit sends.
pub fn track_can_emit_send(key: &str) -> bool {
    key == TRACK_KEY_INPUT || is_remote_track_key(key)
}

/// Graceful degradation status per ADR 0005 Section 5.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PresetV2PipelineStatus {
    Active,
    InactiveUnsupportedPipeline,
}

/// Send routing mode between tracks.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PresetV2SendMode {
    Audio,
    Sidechain,
}

/// Platform identifier for platform-native plugin slots.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PresetV2NativePlatform {
    Apple,
    Windows,
    Linux,
}

/// Native plugin binary format identifier.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
pub enum PresetV2NativeSource {
    #[serde(rename = "audioUnit")]
    AudioUnit,
    #[serde(rename = "vst3")]
    Vst3,
    #[serde(rename = "clap")]
    Clap,
}

/// Decoupled cross-track audio/sidechain send route.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PresetV2Route {
    pub source_key: String,
    pub destination_key: String,
    pub mode: PresetV2SendMode,
    pub gain: f32,
}

impl PresetV2Route {
    /// Classifies runtime availability under Option B (no per-remote pre-mix DSP pipeline).
    pub fn pipeline_status(&self, supports_remote_tracks: bool) -> PresetV2PipelineStatus {
        if !supports_remote_tracks
            && (is_remote_track_key(&self.source_key) || is_remote_track_key(&self.destination_key))
        {
            PresetV2PipelineStatus::InactiveUnsupportedPipeline
        } else {
            PresetV2PipelineStatus::Active
        }
    }
}

/// Canonical parameters for `builtin.eq` (HPF + peaking mid + high shelf).
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BuiltinEqParams {
    pub hpf_hz: f32,
    pub mid_freq_hz: f32,
    pub mid_gain_db: f32,
    pub mid_q: f32,
    pub high_shelf_hz: f32,
    pub high_shelf_gain_db: f32,
}

impl Default for BuiltinEqParams {
    fn default() -> Self {
        Self {
            hpf_hz: 80.0,
            mid_freq_hz: 2500.0,
            mid_gain_db: 0.0,
            mid_q: 1.0,
            high_shelf_hz: 8000.0,
            high_shelf_gain_db: 0.0,
        }
    }
}

/// Canonical parameters for `builtin.gate`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BuiltinGateParams {
    pub threshold_db: f32,
    pub hysteresis_db: f32,
    pub range_db: f32,
    pub attack_ms: f32,
    pub hold_ms: f32,
    pub release_ms: f32,
}

impl Default for BuiltinGateParams {
    fn default() -> Self {
        Self {
            threshold_db: -45.0,
            hysteresis_db: 4.0,
            range_db: -40.0,
            attack_ms: 2.0,
            hold_ms: 50.0,
            release_ms: 120.0,
        }
    }
}

/// Canonical parameters for `builtin.compressor`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BuiltinCompressorParams {
    pub threshold_db: f32,
    pub ratio: f32,
    pub attack_ms: f32,
    pub release_ms: f32,
    pub makeup_gain_db: f32,
}

impl Default for BuiltinCompressorParams {
    fn default() -> Self {
        Self {
            threshold_db: -18.0,
            ratio: 4.0,
            attack_ms: 5.0,
            release_ms: 80.0,
            makeup_gain_db: 0.0,
        }
    }
}

/// Canonical parameters for `builtin.ducker`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BuiltinDuckerParams {
    pub threshold_db: f32,
    pub depth_db: f32,
    pub ratio: f32,
    pub attack_ms: f32,
    pub hold_ms: f32,
    pub release_ms: f32,
}

impl Default for BuiltinDuckerParams {
    fn default() -> Self {
        Self {
            threshold_db: -24.0,
            depth_db: -12.0,
            ratio: 6.0,
            attack_ms: 5.0,
            hold_ms: 120.0,
            release_ms: 250.0,
        }
    }
}

/// Canonical parameters for `builtin.limiter`.
#[derive(Debug, Clone, Copy, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct BuiltinLimiterParams {
    pub ceiling_db: f32,
    pub release_ms: f32,
    pub input_gain_db: f32,
}

impl Default for BuiltinLimiterParams {
    fn default() -> Self {
        Self {
            ceiling_db: -1.0,
            release_ms: 50.0,
            input_gain_db: 0.0,
        }
    }
}

/// Tagged specification for zero-dependency built-in DSP nodes.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type_id", content = "parameters")]
pub enum BuiltinNodeSpec {
    #[serde(rename = "builtin.eq")]
    Eq(BuiltinEqParams),
    #[serde(rename = "builtin.gate")]
    Gate(BuiltinGateParams),
    #[serde(rename = "builtin.compressor")]
    Compressor(BuiltinCompressorParams),
    #[serde(rename = "builtin.ducker")]
    Ducker(BuiltinDuckerParams),
    #[serde(rename = "builtin.limiter")]
    Limiter(BuiltinLimiterParams),
}

impl BuiltinNodeSpec {
    /// Returns the canonical wire `type_id` string.
    pub fn type_id(&self) -> &'static str {
        match self {
            Self::Eq(_) => "builtin.eq",
            Self::Gate(_) => "builtin.gate",
            Self::Compressor(_) => "builtin.compressor",
            Self::Ducker(_) => "builtin.ducker",
            Self::Limiter(_) => "builtin.limiter",
        }
    }

    pub fn validate(&self, prefix: &str) -> Result<(), PresetV2Error> {
        match self {
            Self::Eq(p) => {
                check_range(prefix, "hpf_hz", p.hpf_hz, 20.0, 500.0)?;
                check_range(prefix, "mid_freq_hz", p.mid_freq_hz, 200.0, 8000.0)?;
                check_range(prefix, "mid_gain_db", p.mid_gain_db, -18.0, 18.0)?;
                check_range(prefix, "mid_q", p.mid_q, 0.3, 10.0)?;
                check_range(prefix, "high_shelf_hz", p.high_shelf_hz, 2000.0, 16000.0)?;
                check_range(
                    prefix,
                    "high_shelf_gain_db",
                    p.high_shelf_gain_db,
                    -18.0,
                    18.0,
                )?;
            }
            Self::Gate(p) => {
                check_range(prefix, "threshold_db", p.threshold_db, -80.0, 0.0)?;
                check_range(prefix, "hysteresis_db", p.hysteresis_db, 0.0, 24.0)?;
                check_range(prefix, "range_db", p.range_db, -80.0, 0.0)?;
                check_range(prefix, "attack_ms", p.attack_ms, 0.1, 100.0)?;
                check_range(prefix, "hold_ms", p.hold_ms, 0.0, 1000.0)?;
                check_range(prefix, "release_ms", p.release_ms, 5.0, 2000.0)?;
            }
            Self::Compressor(p) => {
                check_range(prefix, "threshold_db", p.threshold_db, -60.0, 0.0)?;
                check_range(prefix, "ratio", p.ratio, 1.0, 20.0)?;
                check_range(prefix, "attack_ms", p.attack_ms, 0.1, 200.0)?;
                check_range(prefix, "release_ms", p.release_ms, 5.0, 2000.0)?;
                check_range(prefix, "makeup_gain_db", p.makeup_gain_db, 0.0, 24.0)?;
            }
            Self::Ducker(p) => {
                check_range(prefix, "threshold_db", p.threshold_db, -60.0, 0.0)?;
                check_range(prefix, "depth_db", p.depth_db, -48.0, 0.0)?;
                check_range(prefix, "ratio", p.ratio, 1.0, 20.0)?;
                check_range(prefix, "attack_ms", p.attack_ms, 0.1, 200.0)?;
                check_range(prefix, "hold_ms", p.hold_ms, 0.0, 2000.0)?;
                check_range(prefix, "release_ms", p.release_ms, 10.0, 3000.0)?;
            }
            Self::Limiter(p) => {
                check_range(prefix, "ceiling_db", p.ceiling_db, -24.0, 0.0)?;
                check_range(prefix, "release_ms", p.release_ms, 5.0, 1000.0)?;
                check_range(prefix, "input_gain_db", p.input_gain_db, 0.0, 24.0)?;
            }
        }
        Ok(())
    }
}

/// A single processing slot in a Preset v2 chain.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "kind", rename_all = "snake_case")]
pub enum PresetV2Node {
    Builtin {
        #[serde(flatten)]
        spec: BuiltinNodeSpec,
        name: String,
        bypassed: bool,
        stage_gain: f32,
        mix: f32,
        auto_load: bool,
    },
    PlatformNative {
        platform: PresetV2NativePlatform,
        source: PresetV2NativeSource,
        identifier: String,
        name: String,
        subtitle: String,
        bypassed: bool,
        stage_gain: f32,
        mix: f32,
        auto_load: bool,
        #[serde(default)]
        saved_parameter_values: BTreeMap<String, f32>,
    },
}

impl PresetV2Node {
    /// Classifies node availability for a given target platform and pipeline mode.
    pub fn pipeline_status(
        &self,
        source_track_key: &str,
        current_platform: PresetV2NativePlatform,
        supports_remote_tracks: bool,
    ) -> PresetV2PipelineStatus {
        if !supports_remote_tracks && is_remote_track_key(source_track_key) {
            return PresetV2PipelineStatus::InactiveUnsupportedPipeline;
        }
        match self {
            Self::Builtin { .. } => PresetV2PipelineStatus::Active,
            Self::PlatformNative { platform, .. } => {
                if *platform == current_platform {
                    PresetV2PipelineStatus::Active
                } else {
                    PresetV2PipelineStatus::InactiveUnsupportedPipeline
                }
            }
        }
    }

    pub fn validate(&self, index: usize) -> Result<(), PresetV2Error> {
        let prefix = format!("nodes[{index}]");
        match self {
            Self::Builtin {
                spec,
                name,
                stage_gain,
                mix,
                ..
            } => {
                check_non_empty_len(&prefix, "name", name, 128)?;
                check_range(
                    &prefix,
                    "stage_gain",
                    *stage_gain,
                    PRESET_MIN_STAGE_GAIN,
                    PRESET_MAX_STAGE_GAIN,
                )?;
                check_range(&prefix, "mix", *mix, PRESET_MIN_MIX, PRESET_MAX_MIX)?;
                spec.validate(&format!("{prefix}.parameters"))?;
            }
            Self::PlatformNative {
                identifier,
                name,
                subtitle,
                stage_gain,
                mix,
                saved_parameter_values,
                ..
            } => {
                check_non_empty_len(&prefix, "identifier", identifier, 256)?;
                check_non_empty_len(&prefix, "name", name, 128)?;
                if subtitle.len() > 256 {
                    return Err(PresetV2Error::new(
                        format!("{prefix}.subtitle"),
                        "exceeds max length 256",
                    ));
                }
                check_range(
                    &prefix,
                    "stage_gain",
                    *stage_gain,
                    PRESET_MIN_STAGE_GAIN,
                    PRESET_MAX_STAGE_GAIN,
                )?;
                check_range(&prefix, "mix", *mix, PRESET_MIN_MIX, PRESET_MAX_MIX)?;
                for (k, v) in saved_parameter_values {
                    if !v.is_finite() {
                        return Err(PresetV2Error::new(
                            format!("{prefix}.saved_parameter_values.{k}"),
                            "must be finite",
                        ));
                    }
                }
            }
        }
        Ok(())
    }
}

/// Platform-agnostic Preset v2 document aligned with `protocol/preset-v2.schema.json`.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(deny_unknown_fields)]
pub struct PresetV2 {
    pub schema_version: u32,
    pub name: String,
    pub exported_at: String,
    pub source_track_key: String,
    pub source_track_title: String,
    pub slot_count: usize,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub migrated_from_version: Option<u32>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub legacy_source_track_key: Option<String>,
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub legacy_source_track_title: Option<String>,
    pub nodes: Vec<PresetV2Node>,
    #[serde(default)]
    pub routes: Vec<PresetV2Route>,
}

impl PresetV2 {
    /// Validates schema version, bounds, track keys, node parameters, and send routes.
    pub fn validate(&self) -> Result<(), PresetV2Error> {
        if self.schema_version != PRESET_V2_SCHEMA_VERSION {
            return Err(PresetV2Error::new(
                "schema_version",
                format!(
                    "expected {PRESET_V2_SCHEMA_VERSION}, got {}",
                    self.schema_version
                ),
            ));
        }
        check_non_empty_len("", "name", &self.name, 128)?;
        if self.exported_at.trim().is_empty() {
            return Err(PresetV2Error::new("exported_at", "must not be empty"));
        }
        if !is_valid_track_key(&self.source_track_key) {
            return Err(PresetV2Error::new(
                "source_track_key",
                format!("invalid track key '{}'", self.source_track_key),
            ));
        }
        check_non_empty_len("", "source_track_title", &self.source_track_title, 128)?;
        if !(PRESET_MIN_SLOT_COUNT..=PRESET_MAX_SLOT_COUNT).contains(&self.slot_count) {
            return Err(PresetV2Error::new(
                "slot_count",
                format!(
                    "must be in {PRESET_MIN_SLOT_COUNT}..={PRESET_MAX_SLOT_COUNT}, got {}",
                    self.slot_count
                ),
            ));
        }
        if self.nodes.len() > PRESET_MAX_SLOT_COUNT {
            return Err(PresetV2Error::new(
                "nodes",
                format!("exceeds max count {PRESET_MAX_SLOT_COUNT}"),
            ));
        }
        if self.routes.len() > PRESET_MAX_ROUTE_COUNT {
            return Err(PresetV2Error::new(
                "routes",
                format!("exceeds max count {PRESET_MAX_ROUTE_COUNT}"),
            ));
        }
        if let Some(v) = self.migrated_from_version {
            if v != 1 {
                return Err(PresetV2Error::new(
                    "migrated_from_version",
                    format!("expected 1 when present, got {v}"),
                ));
            }
        }
        for (i, node) in self.nodes.iter().enumerate() {
            node.validate(i)?;
        }
        validate_routes(&self.routes)?;
        Ok(())
    }
}

/// Validates send route keys, gain bounds, terminal-bus rules, sidetone rules,
/// and feedback cycle freedom via DFS.
pub fn validate_routes(routes: &[PresetV2Route]) -> Result<(), PresetV2Error> {
    let mut adjacency: HashMap<&str, Vec<&str>> = HashMap::new();
    for (i, route) in routes.iter().enumerate() {
        let prefix = format!("routes[{i}]");
        if !is_valid_track_key(&route.source_key) {
            return Err(PresetV2Error::new(
                format!("{prefix}.source_key"),
                format!("invalid track key '{}'", route.source_key),
            ));
        }
        if !is_valid_track_key(&route.destination_key) {
            return Err(PresetV2Error::new(
                format!("{prefix}.destination_key"),
                format!("invalid track key '{}'", route.destination_key),
            ));
        }
        if !track_can_emit_send(&route.source_key) {
            return Err(PresetV2Error::new(
                format!("{prefix}.source_key"),
                format!("track '{}' cannot emit sends", route.source_key),
            ));
        }
        if route.source_key == route.destination_key {
            return Err(PresetV2Error::new(
                prefix,
                "self-send route is not permitted",
            ));
        }
        if route.destination_key == TRACK_KEY_SIDETONE {
            if route.source_key != TRACK_KEY_INPUT {
                return Err(PresetV2Error::new(
                    format!("{prefix}.source_key"),
                    "sidetone only accepts sends from input",
                ));
            }
            if route.mode != PresetV2SendMode::Audio {
                return Err(PresetV2Error::new(
                    format!("{prefix}.mode"),
                    "sidetone only accepts audio sends",
                ));
            }
        }
        check_range(
            &prefix,
            "gain",
            route.gain,
            PRESET_MIN_SEND_GAIN,
            PRESET_MAX_SEND_GAIN,
        )?;
        if would_create_cycle(&route.source_key, &route.destination_key, &adjacency) {
            return Err(PresetV2Error::new(
                prefix,
                format!(
                    "route {} -> {} would create a feedback cycle",
                    route.source_key, route.destination_key
                ),
            ));
        }
        adjacency
            .entry(route.source_key.as_str())
            .or_default()
            .push(route.destination_key.as_str());
    }
    Ok(())
}

fn would_create_cycle(
    source: &str,
    destination: &str,
    adjacency: &HashMap<&str, Vec<&str>>,
) -> bool {
    if source == destination {
        return true;
    }
    let mut visited = HashSet::new();
    let mut stack = vec![destination];
    while let Some(current) = stack.pop() {
        if current == source {
            return true;
        }
        if !visited.insert(current) {
            continue;
        }
        if let Some(neighbors) = adjacency.get(current) {
            stack.extend(neighbors.iter().copied());
        }
    }
    false
}

fn check_non_empty_len(
    prefix: &str,
    field: &str,
    value: &str,
    max_len: usize,
) -> Result<(), PresetV2Error> {
    let full = if prefix.is_empty() {
        field.to_string()
    } else {
        format!("{prefix}.{field}")
    };
    if value.trim().is_empty() {
        return Err(PresetV2Error::new(full, "must not be empty"));
    }
    if value.len() > max_len {
        return Err(PresetV2Error::new(
            full,
            format!("exceeds max length {max_len}"),
        ));
    }
    Ok(())
}

fn check_range(
    prefix: &str,
    field: &str,
    value: f32,
    min: f32,
    max: f32,
) -> Result<(), PresetV2Error> {
    let full = format!("{prefix}.{field}");
    if !value.is_finite() {
        return Err(PresetV2Error::new(full, "must be finite"));
    }
    if value < min || value > max {
        return Err(PresetV2Error::new(
            full,
            format!("must be in [{min}, {max}], got {value}"),
        ));
    }
    Ok(())
}

fn sanitize_bounded(value: f32, default: f32, min: f32, max: f32) -> f32 {
    if value.is_finite() {
        value.clamp(min, max)
    } else {
        default
    }
}

fn default_true() -> bool {
    true
}

fn default_one() -> f32 {
    1.0
}

fn default_v1() -> u32 {
    1
}

fn default_audio_unit_source() -> String {
    "audioUnit".to_string()
}

/// Legacy v1 `.mumbletrackpreset` plugin entry (read-only import source).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LegacyPresetV1Plugin {
    pub name: String,
    pub subtitle: String,
    #[serde(default = "default_audio_unit_source")]
    pub source: String,
    pub identifier: String,
    #[serde(default)]
    pub bypassed: bool,
    #[serde(default = "default_one")]
    pub stage_gain: f32,
    #[serde(default = "default_one")]
    pub mix: f32,
    #[serde(default = "default_true")]
    pub auto_load: bool,
    #[serde(default)]
    pub saved_parameter_values: BTreeMap<String, f32>,
}

/// Legacy v1 `.mumbletrackpreset` file (read-only import source).
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "camelCase")]
pub struct LegacyPresetV1File {
    #[serde(default = "default_v1")]
    pub version: u32,
    #[serde(default)]
    pub exported_at: String,
    pub name: String,
    pub source_track_key: String,
    pub source_track_title: String,
    #[serde(default)]
    pub slot_count: usize,
    pub plugins: Vec<LegacyPresetV1Plugin>,
}

/// Read-only lossless importer from legacy v1 `.mumbletrackpreset` to [`PresetV2`].
/// Never mutates the input file.
pub fn import_v1_preset(legacy: &LegacyPresetV1File) -> Result<PresetV2, PresetV2Error> {
    let migrated_key = migrate_track_key(&legacy.source_track_key);
    let was_legacy_master = legacy.source_track_key == TRACK_KEY_LEGACY_MASTER_BUS;
    let migrated_title = if was_legacy_master {
        "Master Bus 1".to_string()
    } else {
        legacy.source_track_title.clone()
    };

    let exported_at = if legacy.exported_at.trim().is_empty() {
        "1970-01-01T00:00:00Z".to_string()
    } else {
        legacy.exported_at.clone()
    };

    let nodes = legacy
        .plugins
        .iter()
        .enumerate()
        .map(|(idx, p)| {
            let source = match p.source.as_str() {
                "audioUnit" => PresetV2NativeSource::AudioUnit,
                "vst3" => PresetV2NativeSource::Vst3,
                "clap" => PresetV2NativeSource::Clap,
                other => {
                    return Err(PresetV2Error::new(
                        format!("plugins[{idx}].source"),
                        format!("unsupported legacy plugin source '{other}'"),
                    ));
                }
            };
            Ok(PresetV2Node::PlatformNative {
                platform: PresetV2NativePlatform::Apple,
                source,
                identifier: p.identifier.clone(),
                name: p.name.clone(),
                subtitle: p.subtitle.clone(),
                bypassed: p.bypassed,
                stage_gain: sanitize_bounded(
                    p.stage_gain,
                    1.0,
                    PRESET_MIN_STAGE_GAIN,
                    PRESET_MAX_STAGE_GAIN,
                ),
                mix: sanitize_bounded(p.mix, 1.0, PRESET_MIN_MIX, PRESET_MAX_MIX),
                auto_load: p.auto_load,
                saved_parameter_values: p.saved_parameter_values.clone(),
            })
        })
        .collect::<Result<Vec<_>, _>>()?;

    let raw_slots = legacy
        .slot_count
        .max(nodes.len())
        .max(PRESET_MIN_SLOT_COUNT);
    let slot_count = raw_slots.clamp(PRESET_MIN_SLOT_COUNT, PRESET_MAX_SLOT_COUNT);

    let preset = PresetV2 {
        schema_version: PRESET_V2_SCHEMA_VERSION,
        name: legacy.name.clone(),
        exported_at,
        source_track_key: migrated_key,
        source_track_title: migrated_title,
        slot_count,
        migrated_from_version: Some(1),
        legacy_source_track_key: Some(legacy.source_track_key.clone()),
        legacy_source_track_title: Some(legacy.source_track_title.clone()),
        nodes,
        routes: Vec::new(),
    };
    preset.validate()?;
    Ok(preset)
}

/// Parses and imports a legacy v1 `.mumbletrackpreset` JSON payload read-only into [`PresetV2`].
pub fn import_v1_preset_json(raw_json: &str) -> Result<PresetV2, PresetV2Error> {
    let legacy: LegacyPresetV1File =
        serde_json::from_str(raw_json).map_err(|e| PresetV2Error::new("json", e.to_string()))?;
    import_v1_preset(&legacy)
}

#[cfg(test)]
mod tests {
    use super::*;

    const VOICE_CHAIN_V2_FIXTURE: &str =
        include_str!("../../../../protocol/fixtures/preset-v2/voice-chain-v2.json");
    const LEGACY_MASTER_V1_FIXTURE: &str =
        include_str!("../../../../protocol/fixtures/preset-v2/legacy-master-v1.mumbletrackpreset");

    #[test]
    fn shared_fixture_round_trips_and_validates() {
        let parsed: PresetV2 =
            serde_json::from_str(VOICE_CHAIN_V2_FIXTURE).expect("parse shared Preset v2 fixture");
        parsed.validate().expect("fixture should validate");

        assert_eq!(parsed.schema_version, 2);
        assert_eq!(parsed.source_track_key, "masterBus1");
        assert_eq!(parsed.nodes.len(), 6);
        assert_eq!(parsed.routes.len(), 2);

        // Verify all 5 canonical builtin type IDs plus platform_native.
        let type_ids: Vec<&str> = parsed
            .nodes
            .iter()
            .filter_map(|n| match n {
                PresetV2Node::Builtin { spec, .. } => Some(spec.type_id()),
                PresetV2Node::PlatformNative { .. } => None,
            })
            .collect();
        assert_eq!(
            type_ids,
            vec![
                "builtin.eq",
                "builtin.gate",
                "builtin.compressor",
                "builtin.ducker",
                "builtin.limiter",
            ]
        );

        // Re-serialize and verify structural equality on round-trip.
        let encoded = serde_json::to_string_pretty(&parsed).expect("serialize Preset v2");
        let reparsed: PresetV2 = serde_json::from_str(&encoded).expect("reparse Preset v2");
        assert_eq!(parsed, reparsed);

        // Verify ADR 0005 graceful degradation classification.
        assert_eq!(
            parsed.nodes[0].pipeline_status("masterBus1", PresetV2NativePlatform::Linux, false),
            PresetV2PipelineStatus::Active
        );
        assert_eq!(
            parsed.nodes[5].pipeline_status("masterBus1", PresetV2NativePlatform::Windows, false),
            PresetV2PipelineStatus::InactiveUnsupportedPipeline
        );
        assert_eq!(
            parsed.nodes[5].pipeline_status("masterBus1", PresetV2NativePlatform::Apple, false),
            PresetV2PipelineStatus::Active
        );
        assert_eq!(
            parsed.routes[0].pipeline_status(false),
            PresetV2PipelineStatus::Active
        );
        assert_eq!(
            parsed.routes[1].pipeline_status(false),
            PresetV2PipelineStatus::InactiveUnsupportedPipeline
        );
    }

    #[test]
    fn legacy_v1_fixture_imports_read_only_without_data_loss() {
        let imported =
            import_v1_preset_json(LEGACY_MASTER_V1_FIXTURE).expect("import legacy v1 fixture");
        assert_eq!(imported.schema_version, 2);
        assert_eq!(imported.migrated_from_version, Some(1));
        assert_eq!(imported.name, "Legacy Master Chain");
        assert_eq!(imported.source_track_key, "masterBus1");
        assert_eq!(imported.source_track_title, "Master Bus 1");
        assert_eq!(
            imported.legacy_source_track_key.as_deref(),
            Some("masterBus")
        );
        assert_eq!(
            imported.legacy_source_track_title.as_deref(),
            Some("Master Bus (Output)")
        );
        assert_eq!(imported.slot_count, 4);
        assert_eq!(imported.nodes.len(), 2);

        match &imported.nodes[0] {
            PresetV2Node::PlatformNative {
                platform,
                source,
                identifier,
                stage_gain,
                mix,
                bypassed,
                auto_load,
                saved_parameter_values,
                ..
            } => {
                assert_eq!(*platform, PresetV2NativePlatform::Apple);
                assert_eq!(*source, PresetV2NativeSource::AudioUnit);
                assert_eq!(identifier, "au:1635083896:1684237680:1634758764");
                assert_eq!(*stage_gain, 1.25);
                assert_eq!(*mix, 1.0); // missing mix defaulted losslessly
                assert!(!bypassed);
                assert!(*auto_load);
                assert_eq!(saved_parameter_values.get("0"), Some(&-20.0));
                assert_eq!(saved_parameter_values.get("1"), Some(&40.0));
            }
            other => panic!("expected PlatformNative node, got {other:?}"),
        }

        match &imported.nodes[1] {
            PresetV2Node::PlatformNative {
                bypassed,
                mix,
                auto_load,
                saved_parameter_values,
                ..
            } => {
                assert!(*bypassed);
                assert_eq!(*mix, 0.5);
                assert!(!auto_load);
                assert_eq!(saved_parameter_values.get("0"), Some(&0.02));
            }
            other => panic!("expected PlatformNative node, got {other:?}"),
        }

        // Imported preset round-trips cleanly as valid v2 JSON.
        let encoded = serde_json::to_string(&imported).expect("serialize imported v2");
        let reparsed: PresetV2 = serde_json::from_str(&encoded).expect("reparse imported v2");
        reparsed.validate().expect("reparsed imported v2 validates");
        assert_eq!(imported, reparsed);
    }

    #[test]
    fn validation_rejects_out_of_range_non_finite_and_cycles() {
        let mut preset: PresetV2 =
            serde_json::from_str(VOICE_CHAIN_V2_FIXTURE).expect("parse fixture");

        // Wrong schema version.
        preset.schema_version = 1;
        assert!(preset.validate().is_err());
        preset.schema_version = 2;

        // Out-of-range builtin EQ frequency.
        if let PresetV2Node::Builtin {
            spec: BuiltinNodeSpec::Eq(ref mut p),
            ..
        } = preset.nodes[0]
        {
            p.high_shelf_hz = 25_000.0;
        }
        assert!(preset.validate().is_err());
        if let PresetV2Node::Builtin {
            spec: BuiltinNodeSpec::Eq(ref mut p),
            ..
        } = preset.nodes[0]
        {
            p.high_shelf_hz = f32::NAN;
        }
        assert!(preset.validate().is_err());
        if let PresetV2Node::Builtin {
            spec: BuiltinNodeSpec::Eq(ref mut p),
            ..
        } = preset.nodes[0]
        {
            p.high_shelf_hz = 8500.0;
        }

        // Terminal bus cannot emit sends.
        preset.routes.push(PresetV2Route {
            source_key: "masterBus1".to_string(),
            destination_key: "masterBus2".to_string(),
            mode: PresetV2SendMode::Audio,
            gain: 1.0,
        });
        assert!(preset.validate().is_err());
        preset.routes.pop();

        // Indirect cycle remote:a -> remote:b -> remote:a rejected.
        preset.routes.push(PresetV2Route {
            source_key: "remote:a".to_string(),
            destination_key: "remote:b".to_string(),
            mode: PresetV2SendMode::Audio,
            gain: 1.0,
        });
        preset.routes.push(PresetV2Route {
            source_key: "remote:b".to_string(),
            destination_key: "remote:a".to_string(),
            mode: PresetV2SendMode::Sidechain,
            gain: 1.0,
        });
        assert!(preset.validate().is_err());
    }
}
