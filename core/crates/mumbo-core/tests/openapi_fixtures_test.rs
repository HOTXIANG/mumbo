use std::fs;
use std::path::Path;

use mumbo_core::mcp::{
    MediaConnectionQuality, MediaICEState, MediaQoSSnapshot, MediaTransportType,
};
use mumbo_core::{
    ApiErrorEnvelope, Channel, ChatMessage, JoinTokenResponse, MessageFormat, MessageScope,
    PresenceParticipant, PresenceResponse, ServerInfo,
};
use serde::Deserialize;
use serde_json::Value;

fn load_fixture(name: &str) -> String {
    let path = Path::new(env!("CARGO_MANIFEST_DIR"))
        .join("../../../protocol/fixtures")
        .join(name);
    fs::read_to_string(&path)
        .unwrap_or_else(|err| panic!("failed to read fixture {}: {}", path.display(), err))
}

fn without_key(raw: &str, key: &str) -> Value {
    let mut val: Value = serde_json::from_str(raw).expect("valid fixture json");
    let obj = val.as_object_mut().expect("fixture must be a JSON object");
    assert!(
        obj.remove(key).is_some(),
        "expected fixture to contain key {key}"
    );
    val
}

#[derive(Debug, Deserialize)]
struct TestSseEventEnvelope {
    id: u64,
    timestamp: String,
    #[serde(rename = "type")]
    event_type: String,
    channel_id: Option<String>,
    room_name: Option<String>,
    identity: Option<String>,
    action: Option<String>,
    channel: Option<Channel>,
    participants: Option<Vec<PresenceParticipant>>,
    message: Option<ChatMessage>,
}

#[test]
fn server_info_fixture_round_trips_and_rejects_missing_required_field() {
    let raw = load_fixture("server_info.json");
    let info: ServerInfo = serde_json::from_str(&raw).expect("deserialize ServerInfo");
    assert_eq!(info.name, "Mumbo");
    assert_eq!(info.version, "0.1.0");
    assert_eq!(info.protocol_version, "1");
    assert_eq!(info.livekit_url, "ws://localhost:7880");
    assert_eq!(info.root_channel_id, "root");
    assert_eq!(info.channel_count, 3);
    assert_eq!(info.mcp_endpoint.as_deref(), Some("/mcp"));

    let encoded = serde_json::to_string(&info).expect("serialize ServerInfo");
    let round_tripped: ServerInfo = serde_json::from_str(&encoded).expect("round-trip ServerInfo");
    assert_eq!(round_tripped, info);

    let missing = without_key(&raw, "livekit_url");
    assert!(serde_json::from_value::<ServerInfo>(missing).is_err());
}

#[test]
fn channel_fixture_round_trips_and_rejects_missing_required_field() {
    let raw = load_fixture("channel.json");
    let ch: Channel = serde_json::from_str(&raw).expect("deserialize Channel");
    assert_eq!(ch.id, "general");
    assert_eq!(ch.parent_id.as_deref(), Some("root"));
    assert_eq!(ch.name, "General");
    assert_eq!(ch.room_name, "mumbo-general");
    assert!(ch.allow_screen_share);
    assert!(!ch.allow_video);
    assert_eq!(ch.e2ee_mode, "none");
    let perms = ch.my_permissions.as_ref().expect("my_permissions present");
    assert!(perms.speak);
    assert!(perms.screen_share);
    assert!(!perms.write_acl);

    let encoded = serde_json::to_string(&ch).expect("serialize Channel");
    let round_tripped: Channel = serde_json::from_str(&encoded).expect("round-trip Channel");
    assert_eq!(round_tripped, ch);

    let missing = without_key(&raw, "room_name");
    assert!(serde_json::from_value::<Channel>(missing).is_err());
}

#[test]
fn join_token_response_fixture_round_trips_and_rejects_missing_required_field() {
    let raw = load_fixture("join_token_response.json");
    let resp: JoinTokenResponse =
        serde_json::from_str(&raw).expect("deserialize JoinTokenResponse");
    assert_eq!(resp.channel_id, "general");
    assert_eq!(resp.room_name, "mumbo-general");
    assert_eq!(resp.identity, "alice");
    assert_eq!(resp.display_name, "Alice");
    assert_eq!(resp.token, "synthetic-test-token-not-a-jwt");
    assert_eq!(resp.e2ee_mode, "none");

    let encoded = serde_json::to_string(&resp).expect("serialize JoinTokenResponse");
    let round_tripped: JoinTokenResponse =
        serde_json::from_str(&encoded).expect("round-trip JoinTokenResponse");
    assert_eq!(round_tripped, resp);

    let missing = without_key(&raw, "token");
    assert!(serde_json::from_value::<JoinTokenResponse>(missing).is_err());
}

#[test]
fn presence_response_fixture_round_trips_and_rejects_missing_required_field() {
    let raw = load_fixture("presence_response.json");
    let resp: PresenceResponse = serde_json::from_str(&raw).expect("deserialize PresenceResponse");
    assert_eq!(resp.participants.len(), 2);
    assert_eq!(resp.participants[0].identity, "alice");
    assert!(!resp.participants[0].is_muted);
    assert_eq!(resp.participants[1].identity, "bob");
    assert!(resp.participants[1].server_muted);

    let encoded = serde_json::to_string(&resp).expect("serialize PresenceResponse");
    let round_tripped: PresenceResponse =
        serde_json::from_str(&encoded).expect("round-trip PresenceResponse");
    assert_eq!(round_tripped, resp);

    let missing = without_key(&raw, "participants");
    assert!(serde_json::from_value::<PresenceResponse>(missing).is_err());
}

#[test]
fn media_qos_snapshot_fixture_round_trips_and_rejects_missing_required_field() {
    let raw = load_fixture("media_qos_snapshot.json");
    let qos: MediaQoSSnapshot = serde_json::from_str(&raw).expect("deserialize MediaQoSSnapshot");
    assert_eq!(qos.connection_quality, MediaConnectionQuality::Excellent);
    assert_eq!(qos.transport_type, MediaTransportType::Udp);
    assert_eq!(qos.ice_state, MediaICEState::Connected);
    assert_eq!(qos.audio_codec.as_deref(), Some("audio/opus"));
    assert_eq!(qos.rtt_ms, Some(18.5));

    let encoded = serde_json::to_string(&qos).expect("serialize MediaQoSSnapshot");
    let round_tripped: MediaQoSSnapshot =
        serde_json::from_str(&encoded).expect("round-trip MediaQoSSnapshot");
    assert_eq!(round_tripped, qos);

    let missing = without_key(&raw, "connection_quality");
    assert!(serde_json::from_value::<MediaQoSSnapshot>(missing).is_err());
}

#[test]
fn error_response_fixture_round_trips_and_rejects_missing_required_field() {
    let raw = load_fixture("error_response.json");
    let env: ApiErrorEnvelope = serde_json::from_str(&raw).expect("deserialize ApiErrorEnvelope");
    assert_eq!(env.error.code, "channel_not_found");
    assert_eq!(env.error.message, "channel not found");

    let encoded = serde_json::to_string(&env).expect("serialize ApiErrorEnvelope");
    let round_tripped: ApiErrorEnvelope =
        serde_json::from_str(&encoded).expect("round-trip ApiErrorEnvelope");
    assert_eq!(round_tripped, env);

    let missing = without_key(&raw, "error");
    assert!(serde_json::from_value::<ApiErrorEnvelope>(missing).is_err());
}

#[test]
fn sse_event_fixtures_deserialize_nested_dtos() {
    let created: TestSseEventEnvelope =
        serde_json::from_str(&load_fixture("sse_channel_created.json"))
            .expect("deserialize channel_created");
    assert_eq!(created.id, 10);
    assert_eq!(created.event_type, "channel_created");
    assert_eq!(created.channel_id.as_deref(), Some("general"));
    assert_eq!(created.room_name.as_deref(), Some("mumbo-general"));
    assert_eq!(created.channel.expect("channel").room_name, "mumbo-general");

    let updated: TestSseEventEnvelope =
        serde_json::from_str(&load_fixture("sse_channel_updated.json"))
            .expect("deserialize channel_updated");
    assert_eq!(updated.id, 11);
    assert_eq!(updated.event_type, "channel_updated");
    let updated_ch = updated.channel.expect("channel");
    assert!(updated_ch.e2ee_enabled);
    assert_eq!(updated_ch.e2ee_mode, "sframe_shared_key");

    let deleted: TestSseEventEnvelope =
        serde_json::from_str(&load_fixture("sse_channel_deleted.json"))
            .expect("deserialize channel_deleted");
    assert_eq!(deleted.id, 12);
    assert_eq!(deleted.event_type, "channel_deleted");
    assert_eq!(deleted.channel_id.as_deref(), Some("temp-room"));

    let presence: TestSseEventEnvelope =
        serde_json::from_str(&load_fixture("sse_presence_updated.json"))
            .expect("deserialize presence_updated");
    assert_eq!(presence.id, 13);
    assert_eq!(presence.event_type, "presence_updated");
    assert_eq!(presence.action.as_deref(), Some("participant_joined"));
    assert_eq!(presence.identity.as_deref(), Some("alice"));
    assert_eq!(presence.participants.expect("participants").len(), 1);

    let raw_msg = load_fixture("sse_message_created.json");
    let msg_ev: TestSseEventEnvelope =
        serde_json::from_str(&raw_msg).expect("deserialize message_created");
    assert_eq!(msg_ev.id, 14);
    assert_eq!(msg_ev.event_type, "message_created");
    assert!(!msg_ev.timestamp.is_empty());
    let msg = msg_ev.message.expect("message");
    assert_eq!(msg.id, "msg-1001");
    assert_eq!(msg.seq, 42);
    assert_eq!(msg.scope, MessageScope::Channel);
    assert_eq!(msg.format, MessageFormat::Plain);

    let missing = without_key(&raw_msg, "type");
    assert!(serde_json::from_value::<TestSseEventEnvelope>(missing).is_err());
}
