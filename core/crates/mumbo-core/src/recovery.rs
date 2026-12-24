//! Deterministic dual-plane reconnect policy, disconnect classification,
//! and recovery state machine ported from `clients/apple/Sources/MumboCore/ConnectionRecovery.swift`.

use serde::{Deserialize, Serialize};

/// Safe upper bound for floating-point millisecond values before casting to `u64`.
/// `2^64` is the smallest `f64` strictly greater than `u64::MAX`.
const U64_EXCLUSIVE_UPPER_F64: f64 = 18_446_744_073_709_551_616.0;

/// Configuration for bounded exponential backoff with deterministic jitter.
///
/// All parameters are sanitized on construction (and defensively inside
/// [`ReconnectPolicy::delay_ms`]) so calculations never produce `NaN`,
/// `Infinity`, negative values, or integer overflow.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ReconnectPolicy {
    pub base_delay_ms: f64,
    pub multiplier: f64,
    pub max_delay_ms: f64,
    pub max_attempts: u32,
    pub jitter_fraction: f64,
}

impl Default for ReconnectPolicy {
    fn default() -> Self {
        Self {
            base_delay_ms: 500.0,
            multiplier: 2.0,
            max_delay_ms: 30_000.0,
            max_attempts: 6,
            jitter_fraction: 0.2,
        }
    }
}

impl ReconnectPolicy {
    /// Creates a new sanitized reconnect policy.
    ///
    /// - Non-finite or negative `base_delay_ms` clamps to `0.0`.
    /// - Non-finite or `< 1.0` `multiplier` clamps to `1.0`.
    /// - Non-finite or negative `max_delay_ms` falls back to sanitized
    ///   `base_delay_ms` (or `0.0` when negative).
    /// - Non-finite `jitter_fraction` clamps to `0.0`; finite values clamp to `[0.0, 1.0]`.
    pub fn new(
        base_delay_ms: f64,
        multiplier: f64,
        max_delay_ms: f64,
        max_attempts: u32,
        jitter_fraction: f64,
    ) -> Self {
        let sanitized_base = if base_delay_ms.is_finite() {
            base_delay_ms.max(0.0)
        } else {
            0.0
        };
        let sanitized_multiplier = if multiplier.is_finite() {
            multiplier.max(1.0)
        } else {
            1.0
        };
        let sanitized_max = if max_delay_ms.is_finite() {
            max_delay_ms.max(0.0)
        } else {
            sanitized_base
        };
        let sanitized_jitter = if jitter_fraction.is_finite() {
            jitter_fraction.clamp(0.0, 1.0)
        } else {
            0.0
        };

        Self {
            base_delay_ms: sanitized_base,
            multiplier: sanitized_multiplier,
            max_delay_ms: sanitized_max,
            max_attempts,
            jitter_fraction: sanitized_jitter,
        }
    }

    /// Returns a sanitized copy of `self`, protecting callers that construct
    /// `ReconnectPolicy` directly with struct literal syntax.
    pub fn sanitized(&self) -> Self {
        Self::new(
            self.base_delay_ms,
            self.multiplier,
            self.max_delay_ms,
            self.max_attempts,
            self.jitter_fraction,
        )
    }

    /// Computes the deterministic backoff delay in milliseconds for a 1-based
    /// retry `attempt` using an injected `jitter_unit` clamped to `[0.0, 1.0]`
    /// (`0.5` is the zero-offset midpoint; `NaN` falls back to `0.5`).
    ///
    /// Matches `MumboReconnectPolicy.delay(forAttempt:jitterUnit:)` in Apple
    /// `MumboCore`: `attempt <= 1` returns the capped base delay with jitter,
    /// and the result is always bounded within `[0, max_delay_ms]`.
    pub fn delay_ms(&self, attempt: u32, jitter_unit: f64) -> u64 {
        let policy = self.sanitized();
        if policy.base_delay_ms <= 0.0 || policy.max_delay_ms <= 0.0 {
            return 0;
        }

        let capped = if attempt <= 1 || policy.multiplier <= 1.0 {
            policy.base_delay_ms.min(policy.max_delay_ms)
        } else {
            let exponent = f64::from(attempt - 1);
            let factor = policy.multiplier.powf(exponent);
            if !factor.is_finite() {
                policy.max_delay_ms
            } else {
                let scaled = policy.base_delay_ms * factor;
                if !scaled.is_finite() || scaled >= policy.max_delay_ms {
                    policy.max_delay_ms
                } else {
                    scaled.max(0.0)
                }
            }
        };

        let clamped_unit = clamp_jitter_unit(jitter_unit);
        let centered = (clamped_unit * 2.0) - 1.0;
        let jittered = capped * (1.0 + (centered * policy.jitter_fraction));
        if !jittered.is_finite() {
            return saturating_f64_to_u64(policy.max_delay_ms);
        }
        saturating_f64_to_u64(jittered.clamp(0.0, policy.max_delay_ms).round())
    }

    /// Computes the backoff delay in milliseconds for a 1-based retry `attempt`,
    /// returning `None` when `attempt == 0` or `attempt > self.max_attempts`.
    pub fn checked_delay_ms(&self, attempt: u32, jitter_unit: f64) -> Option<u64> {
        if attempt == 0 || attempt > self.max_attempts {
            return None;
        }
        Some(self.delay_ms(attempt, jitter_unit))
    }
}

fn clamp_jitter_unit(raw: f64) -> f64 {
    if raw.is_nan() {
        0.5
    } else {
        raw.clamp(0.0, 1.0)
    }
}

fn saturating_f64_to_u64(value: f64) -> u64 {
    if !value.is_finite() || value <= 0.0 {
        return 0;
    }
    if value >= U64_EXCLUSIVE_UPPER_F64 {
        return u64::MAX;
    }
    value as u64
}

/// Reason a connection ended, separating transient retryable failures from
/// terminal non-retryable terminations.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum DisconnectReason {
    // Transient retryable reasons
    NetworkLoss,
    TransportTimeout,
    ServerUnavailable,
    UnexpectedClose { message: String },

    // Terminal non-retryable reasons
    UserInitiated,
    Kicked,
    TokenExpiredOrRevoked,
    CredentialStoreLocked,
    InvalidConfiguration,
    ChannelFull,
    DuplicateIdentityRejected,
}

impl DisconnectReason {
    /// Returns `true` only for transient failures eligible for automatic retry.
    pub fn is_retryable(&self) -> bool {
        matches!(
            self,
            Self::NetworkLoss
                | Self::TransportTimeout
                | Self::ServerUnavailable
                | Self::UnexpectedClose { .. }
        )
    }

    /// Returns `true` when reconnect must pause waiting for secure credential storage unlock
    /// instead of downgrading to anonymous or switching identity.
    pub fn is_deferred_for_credential_unlock(&self) -> bool {
        matches!(self, Self::CredentialStoreLocked)
    }
}

/// Explicit lifecycle state for either the control plane or media plane,
/// tagged with a monotonic generation counter to ignore stale callbacks.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum ConnectionLifecycleState {
    Idle,
    Connecting {
        attempt: u32,
        generation: u64,
    },
    Connected {
        room_name: String,
        generation: u64,
    },
    Reconnecting {
        attempt: u32,
        next_delay_ms: u64,
        reason: DisconnectReason,
        generation: u64,
    },
    PausedOffline {
        generation: u64,
    },
    PausedCredentialLocked {
        generation: u64,
    },
    Exhausted {
        last_reason: DisconnectReason,
        total_attempts: u32,
    },
}

impl ConnectionLifecycleState {
    /// Returns `true` if the plane is currently in the [`Self::Connected`] state.
    pub fn is_connected(&self) -> bool {
        matches!(self, Self::Connected { .. })
    }
}

/// Side-effect command emitted by [`ConnectionRecoveryMachine`] transitions.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub enum RecoveryEffect {
    None,
    CancelPendingRetry,
    PauseForCredentialUnlock,
    ScheduleRetry {
        delay_ms: u64,
        attempt: u32,
        generation: u64,
    },
    AttemptConnect {
        attempt: u32,
        generation: u64,
    },
    SurfaceTerminalFailure {
        reason: DisconnectReason,
    },
}

/// Pure, deterministic connection-recovery state machine with generation isolation.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
pub struct ConnectionRecoveryMachine {
    policy: ReconnectPolicy,
    state: ConnectionLifecycleState,
    current_generation: u64,
    attempts_used: u32,
    pending_offline_reason: Option<DisconnectReason>,
    #[serde(default)]
    pending_credential_lock_reason: Option<DisconnectReason>,
}

impl Default for ConnectionRecoveryMachine {
    fn default() -> Self {
        Self::new(ReconnectPolicy::default())
    }
}

impl ConnectionRecoveryMachine {
    /// Creates a new recovery machine starting in [`ConnectionLifecycleState::Idle`].
    pub fn new(policy: ReconnectPolicy) -> Self {
        Self {
            policy: policy.sanitized(),
            state: ConnectionLifecycleState::Idle,
            current_generation: 0,
            attempts_used: 0,
            pending_offline_reason: None,
            pending_credential_lock_reason: None,
        }
    }

    pub fn policy(&self) -> &ReconnectPolicy {
        &self.policy
    }

    pub fn state(&self) -> &ConnectionLifecycleState {
        &self.state
    }

    pub fn current_generation(&self) -> u64 {
        self.current_generation
    }

    /// Starts a fresh initial connection attempt (`attempt == 0`) on a new generation.
    pub fn begin_connect(&mut self) -> RecoveryEffect {
        self.current_generation = self.current_generation.wrapping_add(1);
        self.attempts_used = 0;
        self.pending_offline_reason = None;
        self.pending_credential_lock_reason = None;
        self.state = ConnectionLifecycleState::Connecting {
            attempt: 0,
            generation: self.current_generation,
        };
        RecoveryEffect::AttemptConnect {
            attempt: 0,
            generation: self.current_generation,
        }
    }

    /// Records a successful connection for `generation`, resetting the retry budget.
    pub fn did_connect(&mut self, room_name: impl Into<String>, generation: u64) -> RecoveryEffect {
        if generation != self.current_generation {
            return RecoveryEffect::None;
        }

        match self.state {
            ConnectionLifecycleState::Idle | ConnectionLifecycleState::Exhausted { .. } => {
                RecoveryEffect::None
            }
            ConnectionLifecycleState::Reconnecting { .. } => {
                self.attempts_used = 0;
                self.pending_offline_reason = None;
                self.pending_credential_lock_reason = None;
                self.state = ConnectionLifecycleState::Connected {
                    room_name: room_name.into(),
                    generation: self.current_generation,
                };
                RecoveryEffect::CancelPendingRetry
            }
            ConnectionLifecycleState::Connecting { .. }
            | ConnectionLifecycleState::Connected { .. }
            | ConnectionLifecycleState::PausedOffline { .. }
            | ConnectionLifecycleState::PausedCredentialLocked { .. } => {
                self.attempts_used = 0;
                self.pending_offline_reason = None;
                self.pending_credential_lock_reason = None;
                self.state = ConnectionLifecycleState::Connected {
                    room_name: room_name.into(),
                    generation: self.current_generation,
                };
                RecoveryEffect::None
            }
        }
    }

    /// Processes a disconnect event for `generation`.
    pub fn did_disconnect(
        &mut self,
        reason: DisconnectReason,
        generation: u64,
        is_network_available: bool,
        jitter_unit: f64,
    ) -> RecoveryEffect {
        if generation != self.current_generation {
            return RecoveryEffect::None;
        }

        if matches!(
            self.state,
            ConnectionLifecycleState::Idle | ConnectionLifecycleState::Exhausted { .. }
        ) {
            return RecoveryEffect::None;
        }

        if reason == DisconnectReason::UserInitiated {
            self.current_generation = self.current_generation.wrapping_add(1);
            self.attempts_used = 0;
            self.pending_offline_reason = None;
            self.pending_credential_lock_reason = None;
            self.state = ConnectionLifecycleState::Idle;
            return RecoveryEffect::CancelPendingRetry;
        }

        if reason.is_deferred_for_credential_unlock() {
            self.current_generation = self.current_generation.wrapping_add(1);
            self.pending_credential_lock_reason = self
                .pending_offline_reason
                .take()
                .or_else(|| self.pending_credential_lock_reason.take())
                .or(Some(DisconnectReason::TokenExpiredOrRevoked));
            self.state = ConnectionLifecycleState::PausedCredentialLocked {
                generation: self.current_generation,
            };
            return RecoveryEffect::PauseForCredentialUnlock;
        }

        if !reason.is_retryable() {
            let total = self.attempts_used;
            self.current_generation = self.current_generation.wrapping_add(1);
            self.pending_offline_reason = None;
            self.pending_credential_lock_reason = None;
            self.state = ConnectionLifecycleState::Exhausted {
                last_reason: reason.clone(),
                total_attempts: total,
            };
            return RecoveryEffect::SurfaceTerminalFailure { reason };
        }

        let Some(next_attempt) = self.attempts_used.checked_add(1) else {
            let total = self.attempts_used;
            self.current_generation = self.current_generation.wrapping_add(1);
            self.pending_offline_reason = None;
            self.state = ConnectionLifecycleState::Exhausted {
                last_reason: reason.clone(),
                total_attempts: total,
            };
            return RecoveryEffect::SurfaceTerminalFailure { reason };
        };

        if next_attempt > self.policy.max_attempts {
            let total = self.attempts_used;
            self.current_generation = self.current_generation.wrapping_add(1);
            self.pending_offline_reason = None;
            self.state = ConnectionLifecycleState::Exhausted {
                last_reason: reason.clone(),
                total_attempts: total,
            };
            return RecoveryEffect::SurfaceTerminalFailure { reason };
        }

        self.current_generation = self.current_generation.wrapping_add(1);
        if !is_network_available {
            self.pending_offline_reason = Some(reason);
            self.state = ConnectionLifecycleState::PausedOffline {
                generation: self.current_generation,
            };
            return RecoveryEffect::CancelPendingRetry;
        }

        let delay_ms = self.policy.delay_ms(next_attempt, jitter_unit);
        self.pending_offline_reason = None;
        self.state = ConnectionLifecycleState::Reconnecting {
            attempt: next_attempt,
            next_delay_ms: delay_ms,
            reason,
            generation: self.current_generation,
        };
        RecoveryEffect::ScheduleRetry {
            delay_ms,
            attempt: next_attempt,
            generation: self.current_generation,
        }
    }

    /// Fires a previously scheduled retry timer for `generation`.
    pub fn retry_timer_fired(&mut self, generation: u64) -> RecoveryEffect {
        if generation != self.current_generation {
            return RecoveryEffect::None;
        }

        let (attempt, reason) = match &self.state {
            ConnectionLifecycleState::Reconnecting {
                attempt, reason, ..
            } => (*attempt, reason.clone()),
            _ => return RecoveryEffect::None,
        };

        if attempt > self.policy.max_attempts {
            let total = self.attempts_used;
            self.current_generation = self.current_generation.wrapping_add(1);
            self.pending_offline_reason = None;
            self.state = ConnectionLifecycleState::Exhausted {
                last_reason: reason.clone(),
                total_attempts: total,
            };
            return RecoveryEffect::SurfaceTerminalFailure { reason };
        }

        self.attempts_used = attempt;
        self.pending_offline_reason = None;
        self.current_generation = self.current_generation.wrapping_add(1);
        self.state = ConnectionLifecycleState::Connecting {
            attempt,
            generation: self.current_generation,
        };
        RecoveryEffect::AttemptConnect {
            attempt,
            generation: self.current_generation,
        }
    }

    /// Updates network availability, pausing pending retries when offline and
    /// resuming them without burning retry budget when connectivity returns.
    pub fn network_availability_changed(
        &mut self,
        is_available: bool,
        jitter_unit: f64,
    ) -> RecoveryEffect {
        if !is_available {
            let reason = match &self.state {
                ConnectionLifecycleState::Reconnecting { reason, .. } => reason.clone(),
                _ => return RecoveryEffect::None,
            };
            self.pending_offline_reason = Some(reason);
            self.current_generation = self.current_generation.wrapping_add(1);
            self.state = ConnectionLifecycleState::PausedOffline {
                generation: self.current_generation,
            };
            return RecoveryEffect::CancelPendingRetry;
        }

        if !matches!(self.state, ConnectionLifecycleState::PausedOffline { .. }) {
            return RecoveryEffect::None;
        }

        let reason = self
            .pending_offline_reason
            .clone()
            .unwrap_or(DisconnectReason::NetworkLoss);
        let next_attempt = self.attempts_used.saturating_add(1);
        if next_attempt > self.policy.max_attempts || self.policy.max_attempts == 0 {
            let total = self.attempts_used;
            self.current_generation = self.current_generation.wrapping_add(1);
            self.pending_offline_reason = None;
            self.state = ConnectionLifecycleState::Exhausted {
                last_reason: reason.clone(),
                total_attempts: total,
            };
            return RecoveryEffect::SurfaceTerminalFailure { reason };
        }

        let delay_ms = self.policy.delay_ms(next_attempt, jitter_unit);
        self.current_generation = self.current_generation.wrapping_add(1);
        self.pending_offline_reason = None;
        self.state = ConnectionLifecycleState::Reconnecting {
            attempt: next_attempt,
            next_delay_ms: delay_ms,
            reason,
            generation: self.current_generation,
        };
        RecoveryEffect::ScheduleRetry {
            delay_ms,
            attempt: next_attempt,
            generation: self.current_generation,
        }
    }

    /// Resumes recovery after platform secure storage unlocks from
    /// [`ConnectionLifecycleState::PausedCredentialLocked`] without downgrading identity.
    pub fn credential_store_unlocked(
        &mut self,
        is_network_available: bool,
        jitter_unit: f64,
    ) -> RecoveryEffect {
        if !matches!(
            self.state,
            ConnectionLifecycleState::PausedCredentialLocked { .. }
        ) {
            return RecoveryEffect::None;
        }

        let reason = self
            .pending_credential_lock_reason
            .take()
            .unwrap_or(DisconnectReason::TokenExpiredOrRevoked);
        self.current_generation = self.current_generation.wrapping_add(1);

        if !is_network_available {
            self.pending_offline_reason = Some(if reason.is_retryable() {
                reason
            } else {
                DisconnectReason::NetworkLoss
            });
            self.state = ConnectionLifecycleState::PausedOffline {
                generation: self.current_generation,
            };
            return RecoveryEffect::CancelPendingRetry;
        }

        if reason == DisconnectReason::TokenExpiredOrRevoked {
            self.state = ConnectionLifecycleState::Connecting {
                attempt: self.attempts_used,
                generation: self.current_generation,
            };
            return RecoveryEffect::AttemptConnect {
                attempt: self.attempts_used,
                generation: self.current_generation,
            };
        }

        let next_attempt = self.attempts_used.saturating_add(1);
        if next_attempt > self.policy.max_attempts || self.policy.max_attempts == 0 {
            let total = self.attempts_used;
            self.state = ConnectionLifecycleState::Exhausted {
                last_reason: reason.clone(),
                total_attempts: total,
            };
            return RecoveryEffect::SurfaceTerminalFailure { reason };
        }

        let delay_ms = self.policy.delay_ms(next_attempt, jitter_unit);
        self.state = ConnectionLifecycleState::Reconnecting {
            attempt: next_attempt,
            next_delay_ms: delay_ms,
            reason,
            generation: self.current_generation,
        };
        RecoveryEffect::ScheduleRetry {
            delay_ms,
            attempt: next_attempt,
            generation: self.current_generation,
        }
    }

    /// Cancels active or pending recovery due to explicit user action.
    pub fn cancel_by_user(&mut self) -> RecoveryEffect {
        let should_emit_cancel = match self.state {
            ConnectionLifecycleState::Idle => return RecoveryEffect::None,
            ConnectionLifecycleState::Exhausted { .. } => false,
            ConnectionLifecycleState::Connecting { .. }
            | ConnectionLifecycleState::Connected { .. }
            | ConnectionLifecycleState::Reconnecting { .. }
            | ConnectionLifecycleState::PausedOffline { .. }
            | ConnectionLifecycleState::PausedCredentialLocked { .. } => true,
        };

        self.current_generation = self.current_generation.wrapping_add(1);
        self.attempts_used = 0;
        self.pending_offline_reason = None;
        self.pending_credential_lock_reason = None;
        self.state = ConnectionLifecycleState::Idle;
        if should_emit_cancel {
            RecoveryEffect::CancelPendingRetry
        } else {
            RecoveryEffect::None
        }
    }
}

/// Independent dual-plane state tracking control-plane (HTTP/SSE) and
/// media-plane (LiveKit room) lifecycles so an SSE drop never disconnects media.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct DualPlaneState {
    pub control_state: ConnectionLifecycleState,
    pub media_state: ConnectionLifecycleState,
}

impl Default for DualPlaneState {
    fn default() -> Self {
        Self {
            control_state: ConnectionLifecycleState::Idle,
            media_state: ConnectionLifecycleState::Idle,
        }
    }
}

impl DualPlaneState {
    /// Creates a new dual-plane state with both planes initially idle.
    pub fn new() -> Self {
        Self::default()
    }

    /// Updates only the control-plane lifecycle state; `media_state` is untouched.
    pub fn set_control_state(&mut self, state: ConnectionLifecycleState) {
        self.control_state = state;
    }

    /// Updates only the media-plane lifecycle state; `control_state` is untouched.
    pub fn set_media_state(&mut self, state: ConnectionLifecycleState) {
        self.media_state = state;
    }

    /// Applies a control-plane disconnect without affecting `media_state`.
    pub fn on_control_disconnect(
        &mut self,
        policy: &ReconnectPolicy,
        reason: DisconnectReason,
        attempt: u32,
        generation: u64,
        jitter_unit: f64,
    ) -> RecoveryEffect {
        compute_plane_disconnect(
            &mut self.control_state,
            policy,
            reason,
            attempt,
            generation,
            jitter_unit,
        )
    }

    /// Applies a media-plane disconnect without affecting `control_state`.
    pub fn on_media_disconnect(
        &mut self,
        policy: &ReconnectPolicy,
        reason: DisconnectReason,
        attempt: u32,
        generation: u64,
        jitter_unit: f64,
    ) -> RecoveryEffect {
        compute_plane_disconnect(
            &mut self.media_state,
            policy,
            reason,
            attempt,
            generation,
            jitter_unit,
        )
    }

    /// Returns `true` when the control plane is connected.
    pub fn is_control_connected(&self) -> bool {
        self.control_state.is_connected()
    }

    /// Returns `true` when the media plane is connected.
    pub fn is_media_connected(&self) -> bool {
        self.media_state.is_connected()
    }
}

fn compute_plane_disconnect(
    plane: &mut ConnectionLifecycleState,
    policy: &ReconnectPolicy,
    reason: DisconnectReason,
    attempt: u32,
    generation: u64,
    jitter_unit: f64,
) -> RecoveryEffect {
    if reason == DisconnectReason::UserInitiated {
        *plane = ConnectionLifecycleState::Idle;
        return RecoveryEffect::CancelPendingRetry;
    }
    if reason.is_deferred_for_credential_unlock() {
        *plane = ConnectionLifecycleState::PausedCredentialLocked {
            generation: generation.wrapping_add(1),
        };
        return RecoveryEffect::PauseForCredentialUnlock;
    }
    if !reason.is_retryable() {
        *plane = ConnectionLifecycleState::Exhausted {
            last_reason: reason.clone(),
            total_attempts: attempt,
        };
        return RecoveryEffect::SurfaceTerminalFailure { reason };
    }
    let next_attempt = attempt.saturating_add(1);
    if next_attempt > policy.max_attempts || policy.max_attempts == 0 {
        *plane = ConnectionLifecycleState::Exhausted {
            last_reason: reason.clone(),
            total_attempts: attempt,
        };
        return RecoveryEffect::SurfaceTerminalFailure { reason };
    }
    let next_delay_ms = policy.delay_ms(next_attempt, jitter_unit);
    let next_generation = generation.wrapping_add(1);
    *plane = ConnectionLifecycleState::Reconnecting {
        attempt: next_attempt,
        next_delay_ms,
        reason,
        generation: next_generation,
    };
    RecoveryEffect::ScheduleRetry {
        delay_ms: next_delay_ms,
        attempt: next_attempt,
        generation: next_generation,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn reconnect_policy_exponential_backoff_and_cap() {
        let policy = ReconnectPolicy::new(1_000.0, 2.0, 5_000.0, 6, 0.0);
        assert_eq!(policy.delay_ms(0, 0.5), 1_000);
        assert_eq!(policy.delay_ms(1, 0.5), 1_000);
        assert_eq!(policy.delay_ms(2, 0.5), 2_000);
        assert_eq!(policy.delay_ms(3, 0.5), 4_000);
        assert_eq!(policy.delay_ms(4, 0.5), 5_000);
        assert_eq!(policy.delay_ms(100, 0.5), 5_000);

        assert_eq!(policy.checked_delay_ms(0, 0.5), None);
        assert_eq!(policy.checked_delay_ms(1, 0.5), Some(1_000));
        assert_eq!(policy.checked_delay_ms(6, 0.5), Some(5_000));
        assert_eq!(policy.checked_delay_ms(7, 0.5), None);
    }

    #[test]
    fn reconnect_policy_jitter_clamping_and_non_finite_safety() {
        let policy = ReconnectPolicy::new(10_000.0, 2.0, 30_000.0, 5, 0.2);

        assert_eq!(policy.delay_ms(1, 0.5), 10_000);
        assert_eq!(policy.delay_ms(1, 0.0), 8_000);
        assert_eq!(policy.delay_ms(1, 1.0), 12_000);
        assert_eq!(policy.delay_ms(1, -5.0), 8_000);
        assert_eq!(policy.delay_ms(1, 9.0), 12_000);
        assert_eq!(policy.delay_ms(1, f64::NAN), 10_000);
        assert_eq!(policy.delay_ms(1, f64::NEG_INFINITY), 8_000);
        assert_eq!(policy.delay_ms(1, f64::INFINITY), 12_000);

        assert_eq!(policy.delay_ms(3, 1.0), 30_000);
        assert_eq!(policy.delay_ms(3, 0.5), 30_000);
        assert_eq!(policy.delay_ms(3, 0.0), 24_000);
    }

    #[test]
    fn reconnect_policy_sanitizes_nan_inf_negative_overflow_and_zero_attempts() {
        let invalid = ReconnectPolicy::new(-20.0, f64::NAN, f64::INFINITY, 0, f64::NAN);
        assert_eq!(invalid.base_delay_ms, 0.0);
        assert_eq!(invalid.multiplier, 1.0);
        assert_eq!(invalid.max_delay_ms, 0.0);
        assert_eq!(invalid.jitter_fraction, 0.0);
        assert_eq!(invalid.max_attempts, 0);
        assert_eq!(invalid.delay_ms(1, 0.5), 0);
        assert_eq!(invalid.checked_delay_ms(1, 0.5), None);

        // Struct literal containing raw non-finite values is still sanitized in delay_ms().
        let raw = ReconnectPolicy {
            base_delay_ms: f64::INFINITY,
            multiplier: f64::NEG_INFINITY,
            max_delay_ms: f64::NAN,
            max_attempts: 3,
            jitter_fraction: 42.0,
        };
        assert_eq!(raw.delay_ms(u32::MAX, f64::NAN), 0);

        let extreme = ReconnectPolicy::new(1_000.0, 10.0, 60_000.0, 10, 5.0);
        assert_eq!(extreme.jitter_fraction, 1.0);
        assert_eq!(extreme.delay_ms(u32::MAX, 1.0), 60_000);
        assert_eq!(extreme.delay_ms(1_000_000, 0.5), 60_000);
        assert_eq!(extreme.delay_ms(0, 0.0), 0);

        // Huge finite max_delay_ms saturates cleanly to u64::MAX without UB.
        let huge = ReconnectPolicy::new(1e300, 2.0, 1e300, 5, 0.0);
        assert_eq!(huge.delay_ms(1, 0.5), u64::MAX);
    }

    #[test]
    fn disconnect_reason_retryable_vs_terminal_classification() {
        let retryable = [
            DisconnectReason::NetworkLoss,
            DisconnectReason::TransportTimeout,
            DisconnectReason::ServerUnavailable,
            DisconnectReason::UnexpectedClose {
                message: "stream reset".to_string(),
            },
        ];
        for reason in retryable {
            assert!(reason.is_retryable(), "expected retryable: {reason:?}");
        }

        let terminal = [
            DisconnectReason::UserInitiated,
            DisconnectReason::Kicked,
            DisconnectReason::TokenExpiredOrRevoked,
            DisconnectReason::InvalidConfiguration,
            DisconnectReason::ChannelFull,
            DisconnectReason::DuplicateIdentityRejected,
        ];
        for reason in terminal {
            assert!(!reason.is_retryable(), "expected terminal: {reason:?}");
        }
    }

    #[test]
    fn dual_plane_state_isolates_control_sse_disconnect_from_media() {
        let policy = ReconnectPolicy::new(500.0, 2.0, 5_000.0, 3, 0.0);
        let mut dual = DualPlaneState::new();
        dual.set_control_state(ConnectionLifecycleState::Connected {
            room_name: "sse".to_string(),
            generation: 1,
        });
        dual.set_media_state(ConnectionLifecycleState::Connected {
            room_name: "mumbo-general".to_string(),
            generation: 1,
        });

        // SSE drops transiently -> only control plane enters Reconnecting; media stays Connected.
        let effect = dual.on_control_disconnect(&policy, DisconnectReason::NetworkLoss, 0, 1, 0.5);
        assert_eq!(
            effect,
            RecoveryEffect::ScheduleRetry {
                delay_ms: 500,
                attempt: 1,
                generation: 2,
            }
        );
        assert!(!dual.is_control_connected());
        assert!(dual.is_media_connected());
        assert_eq!(
            dual.media_state,
            ConnectionLifecycleState::Connected {
                room_name: "mumbo-general".to_string(),
                generation: 1,
            }
        );

        // DuplicateIdentityRejected is terminal on media plane without touching control plane.
        let control_before = dual.control_state.clone();
        let media_effect = dual.on_media_disconnect(
            &policy,
            DisconnectReason::DuplicateIdentityRejected,
            0,
            1,
            0.5,
        );
        assert_eq!(
            media_effect,
            RecoveryEffect::SurfaceTerminalFailure {
                reason: DisconnectReason::DuplicateIdentityRejected,
            }
        );
        assert!(!dual.is_media_connected());
        assert_eq!(dual.control_state, control_before);
    }

    #[test]
    fn recovery_machine_handles_retry_exhaustion_zero_budget_and_stale_generation() {
        let policy = ReconnectPolicy::new(1_000.0, 2.0, 10_000.0, 2, 0.0);
        let mut machine = ConnectionRecoveryMachine::new(policy);

        assert_eq!(machine.state(), &ConnectionLifecycleState::Idle);
        let start = machine.begin_connect();
        let g1 = machine.current_generation();
        assert_eq!(
            start,
            RecoveryEffect::AttemptConnect {
                attempt: 0,
                generation: g1,
            }
        );

        // Retry 1 scheduled.
        let d1 = machine.did_disconnect(DisconnectReason::NetworkLoss, g1, true, 0.5);
        let g2 = machine.current_generation();
        assert_eq!(
            d1,
            RecoveryEffect::ScheduleRetry {
                delay_ms: 1_000,
                attempt: 1,
                generation: g2,
            }
        );

        // Stale generation callback ignored.
        assert_eq!(machine.did_connect("stale-room", g1), RecoveryEffect::None);
        assert_eq!(machine.retry_timer_fired(g1), RecoveryEffect::None);

        // Fire retry 1, fail, schedule retry 2.
        let _ = machine.retry_timer_fired(g2);
        let g3 = machine.current_generation();
        let d2 = machine.did_disconnect(DisconnectReason::TransportTimeout, g3, true, 0.5);
        let g4 = machine.current_generation();
        assert_eq!(
            d2,
            RecoveryEffect::ScheduleRetry {
                delay_ms: 2_000,
                attempt: 2,
                generation: g4,
            }
        );

        // Fire retry 2, fail -> exhausted.
        let _ = machine.retry_timer_fired(g4);
        let g5 = machine.current_generation();
        let d3 = machine.did_disconnect(DisconnectReason::ServerUnavailable, g5, true, 0.5);
        assert_eq!(
            d3,
            RecoveryEffect::SurfaceTerminalFailure {
                reason: DisconnectReason::ServerUnavailable,
            }
        );
        assert_eq!(
            machine.state(),
            &ConnectionLifecycleState::Exhausted {
                last_reason: DisconnectReason::ServerUnavailable,
                total_attempts: 2,
            }
        );

        // Zero max_attempts exhausts immediately on transient failure.
        let mut zero_machine =
            ConnectionRecoveryMachine::new(ReconnectPolicy::new(500.0, 2.0, 5_000.0, 0, 0.0));
        let _ = zero_machine.begin_connect();
        let zg = zero_machine.current_generation();
        assert_eq!(
            zero_machine.did_disconnect(DisconnectReason::NetworkLoss, zg, true, 0.5),
            RecoveryEffect::SurfaceTerminalFailure {
                reason: DisconnectReason::NetworkLoss,
            }
        );
    }

    #[test]
    fn credential_store_locked_pauses_and_resumes_without_exhausting() {
        assert!(!DisconnectReason::CredentialStoreLocked.is_retryable());
        assert!(DisconnectReason::CredentialStoreLocked.is_deferred_for_credential_unlock());

        let policy = ReconnectPolicy::new(500.0, 2.0, 5_000.0, 3, 0.0);
        let mut machine = ConnectionRecoveryMachine::new(policy.clone());
        let g1 = match machine.begin_connect() {
            RecoveryEffect::AttemptConnect { generation, .. } => generation,
            other => panic!("expected AttemptConnect, got {other:?}"),
        };
        machine.did_connect("mumbo-root", g1);

        let paused = machine.did_disconnect(
            DisconnectReason::CredentialStoreLocked,
            machine.current_generation(),
            true,
            0.5,
        );
        assert_eq!(paused, RecoveryEffect::PauseForCredentialUnlock);
        assert_eq!(
            machine.state(),
            &ConnectionLifecycleState::PausedCredentialLocked {
                generation: machine.current_generation(),
            }
        );

        let resumed = machine.credential_store_unlocked(true, 0.5);
        assert!(matches!(resumed, RecoveryEffect::AttemptConnect { .. }));

        let mut dual = DualPlaneState {
            control_state: ConnectionLifecycleState::Connected {
                room_name: "ctrl".into(),
                generation: 1,
            },
            media_state: ConnectionLifecycleState::Connected {
                room_name: "mumbo-root".into(),
                generation: 2,
            },
        };
        let effect =
            dual.on_media_disconnect(&policy, DisconnectReason::CredentialStoreLocked, 0, 2, 0.5);
        assert_eq!(effect, RecoveryEffect::PauseForCredentialUnlock);
        assert!(matches!(
            dual.media_state,
            ConnectionLifecycleState::PausedCredentialLocked { .. }
        ));
    }
}
