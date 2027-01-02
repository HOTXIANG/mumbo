//! Pure per-listener track subscription permission builder.
//!
//! LiveKit's `LocalParticipant::set_track_subscription_permissions` applies
//! across all tracks published by the `mumbo-mixer` participant. To enforce
//! that each `mumbo-mix:<listener_identity>` track is subscribable **only** by
//! `<listener_identity>`, this module computes a strict deny-by-default
//! permission set (`all_participants_allowed = false`) with exactly one entry
//! per active mixed listener containing only that listener's mix track SID.
//!
//! Kept free of `livekit` types so it is unit-testable completely offline.

use std::collections::BTreeMap;

use crate::is_mixer_identity;

/// Pure representation of LiveKit's `ParticipantTrackPermission`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ListenerTrackPermission {
    /// Target listener participant identity.
    pub participant_identity: String,
    /// Always `false`: listeners may only subscribe to their own mix track SID.
    pub allow_all: bool,
    /// Track SIDs allowed for `participant_identity` (always length 1).
    pub allowed_track_sids: Vec<String>,
}

/// Complete participant-wide subscription permission specification passed to
/// `LocalParticipant::set_track_subscription_permissions`.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct TrackSubscriptionPermissionSet {
    /// Always `false` so unlisted participants cannot subscribe to any mix track.
    pub all_participants_allowed: bool,
    /// Exactly one entry per active mixed listener, sorted by listener identity.
    pub permissions: Vec<ListenerTrackPermission>,
}

/// Returns the deny-all permission set used immediately after connecting to a
/// room (before publishing any mix track) and during teardown.
pub fn deny_all_permissions() -> TrackSubscriptionPermissionSet {
    TrackSubscriptionPermissionSet {
        all_participants_allowed: false,
        permissions: Vec::new(),
    }
}

/// Builds a strict per-listener subscription permission specification from a
/// `listener_identity -> mix_track_sid` map.
///
/// - `all_participants_allowed` is always `false`.
/// - Each valid `(listener, sid)` entry produces one [`ListenerTrackPermission`]
///   with `allow_all = false` and `allowed_track_sids = vec![sid]`.
/// - Empty listener identities, empty SIDs, and the reserved `mumbo-mixer`
///   identity are ignored.
/// - An empty map yields an empty (deny-all) permission list.
pub fn build_listener_permissions(
    listener_track_sids: &BTreeMap<String, String>,
) -> TrackSubscriptionPermissionSet {
    let mut permissions = Vec::with_capacity(listener_track_sids.len());
    for (listener, sid) in listener_track_sids {
        let listener = listener.trim();
        let sid = sid.trim();
        if listener.is_empty() || sid.is_empty() || is_mixer_identity(listener) {
            continue;
        }
        permissions.push(ListenerTrackPermission {
            participant_identity: listener.to_string(),
            allow_all: false,
            allowed_track_sids: vec![sid.to_string()],
        });
    }
    TrackSubscriptionPermissionSet {
        all_participants_allowed: false,
        permissions,
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn builds_exact_per_listener_permissions() {
        let mut map = BTreeMap::new();
        map.insert("a".to_string(), "TR_a".to_string());
        map.insert("b".to_string(), "TR_b".to_string());

        let spec = build_listener_permissions(&map);
        assert!(!spec.all_participants_allowed);
        assert_eq!(
            spec.permissions,
            vec![
                ListenerTrackPermission {
                    participant_identity: "a".to_string(),
                    allow_all: false,
                    allowed_track_sids: vec!["TR_a".to_string()],
                },
                ListenerTrackPermission {
                    participant_identity: "b".to_string(),
                    allow_all: false,
                    allowed_track_sids: vec!["TR_b".to_string()],
                },
            ]
        );
    }

    #[test]
    fn empty_map_yields_deny_all() {
        let map = BTreeMap::new();
        let spec = build_listener_permissions(&map);
        assert!(!spec.all_participants_allowed);
        assert!(spec.permissions.is_empty());
        assert_eq!(spec, deny_all_permissions());
    }

    #[test]
    fn leaving_listener_is_removed_and_mixer_identity_ignored() {
        let mut map = BTreeMap::new();
        map.insert("a".to_string(), "TR_a".to_string());
        map.insert("b".to_string(), "TR_b".to_string());
        map.insert("mumbo-mixer".to_string(), "TR_mixer".to_string());

        let initial = build_listener_permissions(&map);
        assert_eq!(initial.permissions.len(), 2);

        map.remove("a");
        let after_leave = build_listener_permissions(&map);
        assert!(!after_leave.all_participants_allowed);
        assert_eq!(
            after_leave.permissions,
            vec![ListenerTrackPermission {
                participant_identity: "b".to_string(),
                allow_all: false,
                allowed_track_sids: vec!["TR_b".to_string()],
            }]
        );
    }
}
