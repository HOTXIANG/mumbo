//! LiveKit worker runtime (`--features livekit`): configuration parsing,
//! heartbeat registration, assignment long-polling, multi-room session
//! lifecycle, and graceful shutdown.

pub mod client;
pub mod room;

use std::collections::hash_map::RandomState;
use std::collections::{BTreeSet, HashMap};
use std::fmt;
use std::hash::{BuildHasher, Hasher};
use std::sync::atomic::{AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime, UNIX_EPOCH};

use tokio::sync::{mpsc, watch, Notify};
use tokio::task::JoinHandle;

use crate::control::{
    is_valid_worker_id, MixerHeartbeatRequest, MixerRoomAssignment, SecretString,
};
use crate::worker::client::ControlClient;
use crate::worker::room::{run_room_session, RoomCommand, RoomExitReason};

/// Default room capacity advertised in heartbeats (`MUMBO_MIXER_MAX_ROOMS`).
pub const DEFAULT_MAX_ROOMS: u32 = 32;
/// Bounded assignment long-poll wait in milliseconds (matches OpenAPI ceiling).
pub const ASSIGNMENT_LONG_POLL_WAIT_MS: u32 = 25_000;
/// Grace timeout while unpublishing and disconnecting rooms on shutdown.
const SHUTDOWN_GRACE_SECS: u64 = 10;

/// Environment-driven configuration for the standalone `mumbo-mixer` worker.
#[derive(Clone)]
pub struct WorkerConfig {
    pub server_url: String,
    pub shared_secret: SecretString,
    pub worker_id: String,
    pub max_rooms: u32,
    pub node_ids: Vec<String>,
    pub version: String,
}

impl fmt::Debug for WorkerConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("WorkerConfig")
            .field("server_url", &self.server_url)
            .field("shared_secret", &self.shared_secret)
            .field("worker_id", &self.worker_id)
            .field("max_rooms", &self.max_rooms)
            .field("node_ids", &self.node_ids)
            .field("version", &self.version)
            .finish()
    }
}

impl WorkerConfig {
    /// Parses configuration from process environment variables, failing closed
    /// if `MUMBO_MIXER_SERVER_URL` or `MUMBO_MIXER_SHARED_SECRET` (or
    /// `MUMBO_MIXER_SHARED_SECRET_FILE`) is unset or empty.
    pub fn from_env() -> Result<Self, String> {
        let server_url = std::env::var("MUMBO_MIXER_SERVER_URL")
            .ok()
            .map(|v| v.trim().trim_end_matches('/').to_string())
            .filter(|v| !v.is_empty())
            .ok_or_else(|| "MUMBO_MIXER_SERVER_URL is required".to_string())?;

        let shared_secret = load_shared_secret_from_env()?;

        let worker_id = match std::env::var("MUMBO_MIXER_ID") {
            Ok(raw) if !raw.trim().is_empty() => {
                let id = raw.trim().to_string();
                if !is_valid_worker_id(&id) {
                    return Err(
                        "MUMBO_MIXER_ID must be 1..128 chars of [A-Za-z0-9._:-]".to_string()
                    );
                }
                id
            }
            _ => generate_default_worker_id(),
        };

        let max_rooms = match std::env::var("MUMBO_MIXER_MAX_ROOMS") {
            Ok(raw) if !raw.trim().is_empty() => raw
                .trim()
                .parse::<u32>()
                .map_err(|_| "MUMBO_MIXER_MAX_ROOMS must be a non-negative integer".to_string())?,
            _ => DEFAULT_MAX_ROOMS,
        };

        let node_ids = parse_node_ids(std::env::var("MUMBO_MIXER_NODE_IDS").ok().as_deref());

        Ok(Self {
            server_url,
            shared_secret,
            worker_id,
            max_rooms,
            node_ids,
            version: env!("CARGO_PKG_VERSION").to_string(),
        })
    }

    /// Returns the optional single-node query filter for
    /// `GET /api/v1/internal/mixer/assignments`.
    ///
    /// Per `protocol/openapi.yaml` and `server/internal/api/mixer_internal.go`,
    /// `node_id` is a single ADR-0008 node filter; when serving zero (default)
    /// or multiple nodes, omitting `node_id` lets the server filter by all
    /// `node_ids` declared in the worker's heartbeat.
    pub fn assignment_node_filter(&self) -> Option<&str> {
        if self.node_ids.len() == 1 {
            Some(self.node_ids[0].as_str())
        } else {
            None
        }
    }
}

fn load_shared_secret_from_env() -> Result<SecretString, String> {
    if let Ok(raw) = std::env::var("MUMBO_MIXER_SHARED_SECRET") {
        let trimmed = raw.trim();
        if !trimmed.is_empty() {
            return Ok(SecretString::new(trimmed.to_string()));
        }
    }
    if let Ok(path) = std::env::var("MUMBO_MIXER_SHARED_SECRET_FILE") {
        let path = path.trim();
        if !path.is_empty() {
            let content = std::fs::read_to_string(path).map_err(|err| {
                format!("failed to read MUMBO_MIXER_SHARED_SECRET_FILE ({path}): {err}")
            })?;
            let trimmed = content.trim();
            if !trimmed.is_empty() {
                return Ok(SecretString::new(trimmed.to_string()));
            }
            return Err("MUMBO_MIXER_SHARED_SECRET_FILE is empty".to_string());
        }
    }
    Err(
        "MUMBO_MIXER_SHARED_SECRET (or MUMBO_MIXER_SHARED_SECRET_FILE) is required and must be non-empty"
            .to_string(),
    )
}

fn parse_node_ids(raw: Option<&str>) -> Vec<String> {
    let Some(raw) = raw else {
        return Vec::new();
    };
    let mut set = BTreeSet::new();
    for entry in raw.split(',') {
        let trimmed = entry.trim();
        if !trimmed.is_empty() {
            set.insert(trimmed.to_string());
        }
    }
    set.into_iter().collect()
}

fn generate_default_worker_id() -> String {
    let state = RandomState::new();
    let mut hasher = state.build_hasher();
    let nanos = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.as_nanos())
        .unwrap_or(0);
    hasher.write_u128(nanos);
    hasher.write_u32(std::process::id());
    let suffix = hasher.finish();
    format!("mumbo-mixer-{suffix:016x}")
}

/// Computes a safe heartbeat refresh interval strictly below `ttl_seconds`.
pub fn heartbeat_interval_for_ttl(ttl_seconds: u64) -> Duration {
    let ttl = ttl_seconds.max(2);
    let half = ttl / 2;
    let max_safe = ttl.saturating_sub(2).max(1);
    Duration::from_secs(half.clamp(1, max_safe))
}

/// Bounded exponential backoff with jitter (`250 ms` .. `5_000 ms`).
pub fn jittered_backoff(attempt: u32) -> Duration {
    let shift = attempt.min(5);
    let base_ms = (250_u64.saturating_mul(1_u64 << shift)).min(5_000);
    let jitter_seed = SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|d| d.subsec_nanos() as u64)
        .unwrap_or(0);
    // Jitter in [0.75, 1.25] of base_ms, capped at 5_000 ms.
    let quarter = (base_ms / 4).max(1);
    let offset = jitter_seed % (quarter * 2);
    let with_jitter = base_ms.saturating_sub(quarter).saturating_add(offset);
    Duration::from_millis(with_jitter.clamp(100, 5_000))
}

struct RoomHandle {
    cmd_tx: mpsc::Sender<RoomCommand>,
    latest_generation: Arc<AtomicU64>,
    join: JoinHandle<()>,
}

struct RoomDone {
    room_name: String,
    assignment_generation: u64,
    reason: RoomExitReason,
}

#[derive(Debug, Clone, Copy)]
struct RoomBlock {
    generation: u64,
    e2ee: bool,
}

/// Runs the full `mumbo-mixer` worker until `shutdown_rx` signals `true`.
pub async fn run_worker(
    config: WorkerConfig,
    mut shutdown_rx: watch::Receiver<bool>,
) -> Result<(), String> {
    let client = ControlClient::new(&config.server_url, config.shared_secret.clone())?;
    let active_rooms: Arc<Mutex<BTreeSet<String>>> = Arc::new(Mutex::new(BTreeSet::new()));
    let heartbeat_ttl = Arc::new(AtomicU64::new(15));
    let heartbeat_now = Arc::new(Notify::new());

    // Initial heartbeat registration before entering the assignment long-poll loop.
    let mut init_attempt = 0_u32;
    loop {
        if *shutdown_rx.borrow() {
            return Ok(());
        }
        let req = build_heartbeat_request(&config, &active_rooms);
        match client.heartbeat(&req).await {
            Ok(resp) => {
                heartbeat_ttl.store(resp.heartbeat_ttl_seconds.max(2), Ordering::Relaxed);
                eprintln!(
                    "mumbo-mixer: registered worker_id={} ttl={}s assigned_rooms={}",
                    config.worker_id,
                    resp.heartbeat_ttl_seconds,
                    resp.assigned_rooms.len()
                );
                break;
            }
            Err(err) => {
                eprintln!("mumbo-mixer: initial heartbeat failed: {err}");
                let delay = jittered_backoff(init_attempt);
                init_attempt = init_attempt.saturating_add(1);
                tokio::select! {
                    _ = tokio::time::sleep(delay) => {}
                    _ = shutdown_rx.changed() => {
                        if *shutdown_rx.borrow() {
                            return Ok(());
                        }
                    }
                }
            }
        }
    }

    // Background heartbeat loop — stops immediately when shutdown_rx flips to true.
    let hb_task = {
        let client = client.clone();
        let config = config.clone();
        let active_rooms = active_rooms.clone();
        let heartbeat_ttl = heartbeat_ttl.clone();
        let heartbeat_now = heartbeat_now.clone();
        let mut hb_shutdown = shutdown_rx.clone();
        tokio::spawn(async move {
            let mut failures = 0_u32;
            loop {
                let interval = heartbeat_interval_for_ttl(heartbeat_ttl.load(Ordering::Relaxed));
                tokio::select! {
                    _ = tokio::time::sleep(interval) => {}
                    _ = heartbeat_now.notified() => {}
                    _ = hb_shutdown.changed() => {
                        if *hb_shutdown.borrow() {
                            break;
                        }
                    }
                }
                if *hb_shutdown.borrow() {
                    break;
                }
                let req = build_heartbeat_request(&config, &active_rooms);
                match client.heartbeat(&req).await {
                    Ok(resp) => {
                        failures = 0;
                        heartbeat_ttl.store(resp.heartbeat_ttl_seconds.max(2), Ordering::Relaxed);
                    }
                    Err(err) => {
                        eprintln!("mumbo-mixer: heartbeat error: {err}");
                        let delay = jittered_backoff(failures);
                        failures = failures.saturating_add(1);
                        tokio::select! {
                            _ = tokio::time::sleep(delay) => {}
                            _ = hb_shutdown.changed() => {
                                if *hb_shutdown.borrow() {
                                    break;
                                }
                            }
                        }
                    }
                }
            }
        })
    };

    // Main assignment long-poll & room supervisor loop.
    let mut sessions: HashMap<String, RoomHandle> = HashMap::new();
    let mut blocked_rooms: HashMap<String, RoomBlock> = HashMap::new();
    let (room_done_tx, mut room_done_rx) = mpsc::channel::<RoomDone>(64);
    let mut last_generation: Option<u64> = None;
    let mut poll_failures = 0_u32;

    loop {
        // Drain any rooms that have exited.
        while let Ok(done) = room_done_rx.try_recv() {
            handle_room_done(done, &mut sessions, &mut blocked_rooms, &active_rooms);
        }

        if *shutdown_rx.borrow() {
            break;
        }

        let wait_ms = if last_generation.is_some() {
            ASSIGNMENT_LONG_POLL_WAIT_MS
        } else {
            0
        };
        let poll_fut = client.assignments(
            &config.worker_id,
            config.assignment_node_filter(),
            wait_ms,
            last_generation,
        );

        let poll_result = tokio::select! {
            res = poll_fut => Some(res),
            maybe_done = room_done_rx.recv() => {
                if let Some(done) = maybe_done {
                    handle_room_done(done, &mut sessions, &mut blocked_rooms, &active_rooms);
                }
                None
            }
            _ = shutdown_rx.changed() => {
                if *shutdown_rx.borrow() {
                    break;
                }
                None
            }
        };

        let Some(poll_result) = poll_result else {
            continue;
        };

        match poll_result {
            Ok(resp) => {
                poll_failures = 0;
                last_generation = Some(resp.generation);
                reconcile_assignments(
                    &config,
                    &client,
                    &heartbeat_now,
                    resp.generation,
                    resp.assignments,
                    &mut sessions,
                    &mut blocked_rooms,
                    &active_rooms,
                    &room_done_tx,
                )
                .await;
            }
            Err(err) => {
                if err.is_worker_not_registered() {
                    heartbeat_now.notify_one();
                }
                eprintln!("mumbo-mixer: assignments poll failed: {err}");
                let delay = jittered_backoff(poll_failures);
                poll_failures = poll_failures.saturating_add(1);
                tokio::select! {
                    _ = tokio::time::sleep(delay) => {}
                    maybe_done = room_done_rx.recv() => {
                        if let Some(done) = maybe_done {
                            handle_room_done(done, &mut sessions, &mut blocked_rooms, &active_rooms);
                        }
                    }
                    _ = shutdown_rx.changed() => {
                        if *shutdown_rx.borrow() {
                            break;
                        }
                    }
                }
            }
        }
    }

    // Graceful shutdown: stop heartbeats, unpublish and disconnect all rooms.
    let _ = hb_task.await;
    eprintln!(
        "mumbo-mixer: shutting down, disconnecting {} active room(s)",
        sessions.len()
    );
    let draining: Vec<(String, RoomHandle)> = sessions.drain().collect();
    for (_, handle) in &draining {
        let _ = handle.cmd_tx.send(RoomCommand::Shutdown).await;
    }
    let join_all = async {
        for (_, handle) in draining {
            let _ = handle.join.await;
        }
    };
    let _ = tokio::time::timeout(Duration::from_secs(SHUTDOWN_GRACE_SECS), join_all).await;
    if let Ok(mut guard) = active_rooms.lock() {
        guard.clear();
    }
    Ok(())
}

fn build_heartbeat_request(
    config: &WorkerConfig,
    active_rooms: &Arc<Mutex<BTreeSet<String>>>,
) -> MixerHeartbeatRequest {
    let rooms = match active_rooms.lock() {
        Ok(guard) => guard.iter().cloned().collect(),
        Err(poisoned) => poisoned.into_inner().iter().cloned().collect(),
    };
    MixerHeartbeatRequest {
        worker_id: config.worker_id.clone(),
        node_ids: config.node_ids.clone(),
        active_rooms: rooms,
        version: config.version.clone(),
        capacity_rooms: Some(config.max_rooms),
    }
}

fn handle_room_done(
    done: RoomDone,
    sessions: &mut HashMap<String, RoomHandle>,
    blocked_rooms: &mut HashMap<String, RoomBlock>,
    active_rooms: &Arc<Mutex<BTreeSet<String>>>,
) {
    sessions.remove(&done.room_name);
    if let Ok(mut guard) = active_rooms.lock() {
        guard.remove(&done.room_name);
    }
    match done.reason {
        RoomExitReason::PermanentRejection { e2ee } => {
            blocked_rooms.insert(
                done.room_name,
                RoomBlock {
                    generation: done.assignment_generation,
                    e2ee,
                },
            );
        }
        RoomExitReason::Clean(crate::room_state::RoomLeaveReason::NoHumanParticipants) => {
            // Avoid re-joining an empty room on the same generation before the
            // server processes the participant_left webhook.
            blocked_rooms.insert(
                done.room_name,
                RoomBlock {
                    generation: done.assignment_generation,
                    e2ee: false,
                },
            );
        }
        _ => {}
    }
}

#[allow(clippy::too_many_arguments)]
async fn reconcile_assignments(
    config: &WorkerConfig,
    client: &ControlClient,
    heartbeat_now: &Arc<Notify>,
    generation: u64,
    assignments: Vec<MixerRoomAssignment>,
    sessions: &mut HashMap<String, RoomHandle>,
    blocked_rooms: &mut HashMap<String, RoomBlock>,
    active_rooms: &Arc<Mutex<BTreeSet<String>>>,
    room_done_tx: &mpsc::Sender<RoomDone>,
) {
    let mut assigned_by_name: HashMap<String, MixerRoomAssignment> =
        HashMap::with_capacity(assignments.len());
    for assign in assignments {
        assigned_by_name.insert(assign.room_name.clone(), assign);
    }

    // Drop room blocks for rooms no longer assigned, or non-E2EE blocks on a newer generation.
    blocked_rooms.retain(|room_name, block| {
        if !assigned_by_name.contains_key(room_name) {
            return false;
        }
        if block.e2ee {
            return true;
        }
        block.generation == generation
    });

    // Unassign rooms that disappeared from the assignment list.
    let stale_rooms: Vec<String> = sessions
        .keys()
        .filter(|name| !assigned_by_name.contains_key(*name))
        .cloned()
        .collect();
    for room_name in stale_rooms {
        if let Some(handle) = sessions.get(&room_name) {
            let _ = handle.cmd_tx.send(RoomCommand::Unassign).await;
        }
    }

    // Update existing rooms or spawn new rooms.
    for (room_name, assign) in assigned_by_name {
        if let Some(handle) = sessions.get(&room_name) {
            handle
                .latest_generation
                .store(generation, Ordering::Relaxed);
            // Forward even E2EE or all-direct assignments so the running room
            // tears down, acks transitioning direct listeners, and exits cleanly.
            let _ = handle.cmd_tx.send(RoomCommand::Assignment(assign)).await;
            continue;
        }

        if assign.is_e2ee() {
            blocked_rooms.insert(
                room_name,
                RoomBlock {
                    generation,
                    e2ee: true,
                },
            );
            continue;
        }
        if !assign.has_mixed_listener() {
            // Zero-idle: do not join rooms with no mixed listeners.
            continue;
        }
        if blocked_rooms.contains_key(&room_name) {
            continue;
        }
        if sessions.len() >= config.max_rooms as usize {
            eprintln!(
                "mumbo-mixer: capacity reached ({} rooms); deferring room={room_name}",
                config.max_rooms
            );
            continue;
        }

        let (cmd_tx, cmd_rx) = mpsc::channel(16);
        let latest_generation = Arc::new(AtomicU64::new(generation));
        let task_generation = latest_generation.clone();
        let worker_id = config.worker_id.clone();
        let client_clone = client.clone();
        let hb_clone = heartbeat_now.clone();
        let done_tx = room_done_tx.clone();
        let room_name_clone = room_name.clone();
        if let Ok(mut guard) = active_rooms.lock() {
            guard.insert(room_name.clone());
        }
        let join = tokio::spawn(async move {
            let reason = run_room_session(worker_id, assign, client_clone, hb_clone, cmd_rx).await;
            let _ = done_tx
                .send(RoomDone {
                    room_name: room_name_clone,
                    assignment_generation: task_generation.load(Ordering::Relaxed),
                    reason,
                })
                .await;
        });
        sessions.insert(
            room_name,
            RoomHandle {
                cmd_tx,
                latest_generation,
                join,
            },
        );
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn worker_config_debug_redacts_secret_and_parses_nodes() {
        let secret_val = "top-secret-mixer-bearer-value";
        let cfg = WorkerConfig {
            server_url: "http://127.0.0.1:8080".to_string(),
            shared_secret: SecretString::new(secret_val),
            worker_id: "mixer-test-1".to_string(),
            max_rooms: 32,
            node_ids: parse_node_ids(Some("eu1, default, eu1, ")),
            version: "0.1.0".to_string(),
        };
        let dbg = format!("{cfg:?}");
        assert!(
            !dbg.contains(secret_val),
            "WorkerConfig Debug leaked secret"
        );
        assert!(dbg.contains("[REDACTED]"));
        assert_eq!(cfg.node_ids, vec!["default".to_string(), "eu1".to_string()]);
        assert_eq!(cfg.assignment_node_filter(), None);

        let single = WorkerConfig {
            node_ids: parse_node_ids(Some("eu1")),
            ..cfg
        };
        assert_eq!(single.assignment_node_filter(), Some("eu1"));
    }

    #[test]
    fn heartbeat_interval_stays_strictly_below_ttl() {
        for ttl in [5_u64, 10, 15, 30, 120] {
            let iv = heartbeat_interval_for_ttl(ttl);
            assert!(iv.as_secs() >= 1);
            assert!(iv.as_secs() < ttl, "interval {iv:?} not below ttl {ttl}s");
        }
    }

    #[test]
    fn generated_worker_id_matches_openapi_pattern() {
        let id = generate_default_worker_id();
        assert!(is_valid_worker_id(&id), "invalid generated worker id: {id}");
    }
}
