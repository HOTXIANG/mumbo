package api

import (
	"bytes"
	"encoding/json"
	"os"
	"path/filepath"
	"testing"
)

func loadOpenAPIFixture(t *testing.T, name string) []byte {
	t.Helper()
	path := filepath.Join("..", "..", "..", "protocol", "fixtures", name)
	data, err := os.ReadFile(path)
	if err != nil {
		t.Fatalf("read fixture %s: %v", path, err)
	}
	return data
}

func decodeStrictJSON(t *testing.T, name string, data []byte, dst any) {
	t.Helper()
	dec := json.NewDecoder(bytes.NewReader(data))
	dec.DisallowUnknownFields()
	if err := dec.Decode(dst); err != nil {
		t.Fatalf("strict decode %s: %v", name, err)
	}
}

func assertRequiredJSONKeys(t *testing.T, name string, data []byte, required []string) {
	t.Helper()
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(data, &obj); err != nil {
		t.Fatalf("unmarshal object %s: %v", name, err)
	}
	for _, key := range required {
		if _, ok := obj[key]; !ok {
			t.Errorf("fixture %s missing required key %q", name, key)
		}
	}
}

func assertDroppingRequiredKeyFails(t *testing.T, name string, data []byte, key string, check func([]byte) error) {
	t.Helper()
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(data, &obj); err != nil {
		t.Fatalf("unmarshal %s: %v", name, err)
	}
	if _, ok := obj[key]; !ok {
		t.Fatalf("fixture %s does not contain key %q", name, key)
	}
	delete(obj, key)
	mutated, err := json.Marshal(obj)
	if err != nil {
		t.Fatalf("marshal mutated %s: %v", name, err)
	}
	if err := check(mutated); err == nil {
		t.Fatalf("expected missing required key %q in %s to fail validation", key, name)
	}
}

func validateRequiredKeys(data []byte, required []string) error {
	var obj map[string]json.RawMessage
	if err := json.Unmarshal(data, &obj); err != nil {
		return err
	}
	for _, key := range required {
		if _, ok := obj[key]; !ok {
			return &missingFixtureKeyError{key: key}
		}
	}
	return nil
}

type missingFixtureKeyError struct {
	key string
}

func (e *missingFixtureKeyError) Error() string {
	return "missing required key: " + e.key
}

func TestOpenAPIFixtures_ServerInfoRoundTrip(t *testing.T) {
	raw := loadOpenAPIFixture(t, "server_info.json")
	required := []string{"name", "version", "protocol_version", "livekit_url", "root_channel_id", "channel_count"}
	assertRequiredJSONKeys(t, "server_info.json", raw, required)

	var got serverInfoResponse
	decodeStrictJSON(t, "server_info.json", raw, &got)
	if got.Name != "Mumbo" || got.ChannelCount != 3 || got.MCPEndpoint != "/mcp" || !got.ServerLoopbackEnabled {
		t.Fatalf("unexpected ServerInfo: %+v", got)
	}

	encoded, err := json.Marshal(got)
	if err != nil {
		t.Fatalf("marshal ServerInfo: %v", err)
	}
	var roundTripped serverInfoResponse
	decodeStrictJSON(t, "server_info.json (round-trip)", encoded, &roundTripped)
	if roundTripped != got {
		t.Fatalf("ServerInfo round-trip mismatch: got %+v want %+v", roundTripped, got)
	}

	assertDroppingRequiredKeyFails(t, "server_info.json", raw, "livekit_url", func(b []byte) error {
		return validateRequiredKeys(b, required)
	})
}

func TestOpenAPIFixtures_ChannelRoundTrip(t *testing.T) {
	raw := loadOpenAPIFixture(t, "channel.json")
	required := []string{
		"id", "parent_id", "name", "description", "position", "max_users",
		"room_name", "e2ee_enabled", "e2ee_mode", "created_at",
	}
	assertRequiredJSONKeys(t, "channel.json", raw, required)

	var got channelWithPermissions
	decodeStrictJSON(t, "channel.json", raw, &got)
	if got.ID != "general" || got.ParentID == nil || *got.ParentID != "root" || got.Room != "mumbo-general" {
		t.Fatalf("unexpected Channel: %+v", got)
	}
	if got.MyPermissions == nil || !got.MyPermissions.Speak || !got.MyPermissions.ScreenShare || got.MyPermissions.WriteACL {
		t.Fatalf("unexpected my_permissions: %+v", got.MyPermissions)
	}

	encoded, err := json.Marshal(got)
	if err != nil {
		t.Fatalf("marshal Channel: %v", err)
	}
	var roundTripped channelWithPermissions
	decodeStrictJSON(t, "channel.json (round-trip)", encoded, &roundTripped)
	if roundTripped.ID != got.ID || roundTripped.Room != got.Room || roundTripped.AudioProfile != got.AudioProfile ||
		roundTripped.MyPermissions == nil || *roundTripped.MyPermissions != *got.MyPermissions {
		t.Fatalf("Channel round-trip mismatch: got %+v want %+v", roundTripped, got)
	}

	assertDroppingRequiredKeyFails(t, "channel.json", raw, "room_name", func(b []byte) error {
		return validateRequiredKeys(b, required)
	})
}

func TestOpenAPIFixtures_JoinTokenResponseRoundTrip(t *testing.T) {
	raw := loadOpenAPIFixture(t, "join_token_response.json")
	required := []string{
		"url", "token", "channel_id", "room_name", "identity", "display_name",
		"e2ee_enabled", "e2ee_mode", "expires_at", "token_ttl_seconds", "server_time",
	}
	assertRequiredJSONKeys(t, "join_token_response.json", raw, required)

	var got joinTokenResponse
	decodeStrictJSON(t, "join_token_response.json", raw, &got)
	if got.ChannelID != "general" || got.Identity != "alice" || got.TokenTTLSeconds != 3600 {
		t.Fatalf("unexpected JoinTokenResponse: %+v", got)
	}
	if got.AudioPreset == nil || got.AudioPreset.MaxBitrateBps != 128000 || got.AudioPreset.SampleRateHz != 48000 {
		t.Fatalf("unexpected AudioPreset: %+v", got.AudioPreset)
	}

	encoded, err := json.Marshal(got)
	if err != nil {
		t.Fatalf("marshal JoinTokenResponse: %v", err)
	}
	var roundTripped joinTokenResponse
	decodeStrictJSON(t, "join_token_response.json (round-trip)", encoded, &roundTripped)
	if roundTripped.Token != got.Token || roundTripped.TokenTTLSeconds != got.TokenTTLSeconds || !roundTripped.ExpiresAt.Equal(got.ExpiresAt) {
		t.Fatalf("JoinTokenResponse round-trip mismatch: got %+v want %+v", roundTripped, got)
	}

	assertDroppingRequiredKeyFails(t, "join_token_response.json", raw, "token", func(b []byte) error {
		return validateRequiredKeys(b, required)
	})
}

func TestOpenAPIFixtures_PresenceResponseRoundTrip(t *testing.T) {
	raw := loadOpenAPIFixture(t, "presence_response.json")
	required := []string{"participants"}
	assertRequiredJSONKeys(t, "presence_response.json", raw, required)

	var got presenceResponse
	decodeStrictJSON(t, "presence_response.json", raw, &got)
	if len(got.Participants) != 2 || got.Participants[0].Identity != "alice" || !got.Participants[1].ServerMuted {
		t.Fatalf("unexpected PresenceResponse: %+v", got)
	}

	encoded, err := json.Marshal(got)
	if err != nil {
		t.Fatalf("marshal PresenceResponse: %v", err)
	}
	var roundTripped presenceResponse
	decodeStrictJSON(t, "presence_response.json (round-trip)", encoded, &roundTripped)
	if len(roundTripped.Participants) != len(got.Participants) || roundTripped.Participants[1].Identity != "bob" {
		t.Fatalf("PresenceResponse round-trip mismatch: got %+v want %+v", roundTripped, got)
	}

	assertDroppingRequiredKeyFails(t, "presence_response.json", raw, "participants", func(b []byte) error {
		return validateRequiredKeys(b, required)
	})
}

func TestOpenAPIFixtures_ErrorResponseRoundTrip(t *testing.T) {
	raw := loadOpenAPIFixture(t, "error_response.json")
	assertRequiredJSONKeys(t, "error_response.json", raw, []string{"error"})

	var got errorEnvelope
	decodeStrictJSON(t, "error_response.json", raw, &got)
	if got.Error.Code != "channel_not_found" || got.Error.RoomName != "mumbo-general" || got.Error.Hint == "" {
		t.Fatalf("unexpected ErrorResponse: %+v", got)
	}

	encoded, err := json.Marshal(got)
	if err != nil {
		t.Fatalf("marshal ErrorResponse: %v", err)
	}
	var roundTripped errorEnvelope
	decodeStrictJSON(t, "error_response.json (round-trip)", encoded, &roundTripped)
	if roundTripped != got {
		t.Fatalf("ErrorResponse round-trip mismatch: got %+v want %+v", roundTripped, got)
	}

	assertDroppingRequiredKeyFails(t, "error_response.json", raw, "error", func(b []byte) error {
		return validateRequiredKeys(b, []string{"error"})
	})
}

func TestOpenAPIFixtures_MediaQoSSnapshotSchema(t *testing.T) {
	raw := loadOpenAPIFixture(t, "media_qos_snapshot.json")
	required := []string{"connection_quality", "transport_type", "ice_state", "updated_at"}
	assertRequiredJSONKeys(t, "media_qos_snapshot.json", raw, required)

	// MediaQoSSnapshot is a client-side MCP DTO; validate strictly against OpenAPI contract.
	type mediaQoS struct {
		ConnectionQuality string   `json:"connection_quality"`
		RTTMs             *float64 `json:"rtt_ms"`
		JitterMs          *float64 `json:"jitter_ms"`
		PacketLossRatio   *float64 `json:"packet_loss_ratio"`
		BitrateKbps       *float64 `json:"bitrate_kbps"`
		AudioCodec        *string  `json:"audio_codec"`
		TransportType     string   `json:"transport_type"`
		ICEState          string   `json:"ice_state"`
		UpdatedAt         string   `json:"updated_at"`
	}
	var got mediaQoS
	decodeStrictJSON(t, "media_qos_snapshot.json", raw, &got)
	if got.ConnectionQuality != "excellent" || got.TransportType != "udp" || got.ICEState != "connected" {
		t.Fatalf("unexpected MediaQoSSnapshot: %+v", got)
	}
	if got.PacketLossRatio == nil || *got.PacketLossRatio < 0 || *got.PacketLossRatio > 1 {
		t.Fatalf("packet_loss_ratio out of bounds: %+v", got.PacketLossRatio)
	}
	assertDroppingRequiredKeyFails(t, "media_qos_snapshot.json", raw, "connection_quality", func(b []byte) error {
		return validateRequiredKeys(b, required)
	})
}

func TestOpenAPIFixtures_SSEEventsRoundTrip(t *testing.T) {
	cases := []struct {
		file     string
		wantType string
		required []string
		check    func(*testing.T, PublicEvent)
	}{
		{
			file:     "sse_channel_created.json",
			wantType: PublicEventChannelCreated,
			required: []string{"id", "timestamp", "type", "channel_id", "room_name", "channel"},
			check: func(t *testing.T, ev PublicEvent) {
				if ev.Channel == nil || ev.Channel.ID != "general" || ev.Channel.Room != "mumbo-general" {
					t.Fatalf("unexpected channel_created payload: %+v", ev)
				}
			},
		},
		{
			file:     "sse_channel_updated.json",
			wantType: PublicEventChannelUpdated,
			required: []string{"id", "timestamp", "type", "channel_id", "room_name", "channel"},
			check: func(t *testing.T, ev PublicEvent) {
				if ev.Channel == nil || !ev.Channel.E2EEEnabled || !ev.Channel.HasPassword || ev.Channel.AudioProfile != "music_hifi" {
					t.Fatalf("unexpected channel_updated payload: %+v", ev)
				}
			},
		},
		{
			file:     "sse_channel_deleted.json",
			wantType: PublicEventChannelDeleted,
			required: []string{"id", "timestamp", "type", "channel_id"},
			check: func(t *testing.T, ev PublicEvent) {
				if ev.ChannelID != "temp-room" || ev.Channel != nil {
					t.Fatalf("unexpected channel_deleted payload: %+v", ev)
				}
			},
		},
		{
			file:     "sse_presence_updated.json",
			wantType: PublicEventPresenceUpdated,
			required: []string{"id", "timestamp", "type", "participants"},
			check: func(t *testing.T, ev PublicEvent) {
				if ev.Participants == nil || len(*ev.Participants) != 1 || (*ev.Participants)[0].Identity != "alice" {
					t.Fatalf("unexpected presence_updated payload: %+v", ev)
				}
			},
		},
		{
			file:     "sse_message_created.json",
			wantType: PublicEventMessageCreated,
			required: []string{"id", "timestamp", "type", "channel_id", "message"},
			check: func(t *testing.T, ev PublicEvent) {
				if ev.Message == nil || ev.Message.ID != "msg-1001" || ev.Message.Seq != 42 || ev.Message.Scope != "channel" {
					t.Fatalf("unexpected message_created payload: %+v", ev)
				}
			},
		},
		{
			file:     "sse_message_updated.json",
			wantType: PublicEventMessageUpdated,
			required: []string{"id", "timestamp", "type", "channel_id", "message"},
			check: func(t *testing.T, ev PublicEvent) {
				if ev.Message == nil || ev.Message.ID != "msg-1001" || ev.Message.EditedAt == nil || ev.Message.DeletedAt != nil {
					t.Fatalf("unexpected message_updated payload: %+v", ev)
				}
			},
		},
		{
			file:     "sse_message_deleted.json",
			wantType: PublicEventMessageDeleted,
			required: []string{"id", "timestamp", "type", "channel_id", "message"},
			check: func(t *testing.T, ev PublicEvent) {
				if ev.Message == nil || ev.Message.ID != "msg-1001" || ev.Message.Body != "" || ev.Message.DeletedAt == nil {
					t.Fatalf("unexpected message_deleted payload: %+v", ev)
				}
			},
		},
		{
			file:     "sse_message_reactions_updated.json",
			wantType: PublicEventMessageReactionsUpdated,
			required: []string{"id", "timestamp", "type", "identity", "action", "reaction"},
			check: func(t *testing.T, ev PublicEvent) {
				if ev.Reaction == nil || ev.Reaction.MessageID != "msg-1001" || ev.Reaction.Emoji != "👍" || ev.Reaction.Count != 2 || ev.Reaction.Action != "added" {
					t.Fatalf("unexpected message_reactions_updated payload: %+v", ev)
				}
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.file, func(t *testing.T) {
			raw := loadOpenAPIFixture(t, tc.file)
			assertRequiredJSONKeys(t, tc.file, raw, tc.required)

			var ev PublicEvent
			decodeStrictJSON(t, tc.file, raw, &ev)
			if ev.Type != tc.wantType || ev.ID == 0 || ev.Timestamp.IsZero() {
				t.Fatalf("unexpected event envelope for %s: %+v", tc.file, ev)
			}
			tc.check(t, ev)

			encoded, err := json.Marshal(ev)
			if err != nil {
				t.Fatalf("marshal %s: %v", tc.file, err)
			}
			var roundTripped PublicEvent
			decodeStrictJSON(t, tc.file+" (round-trip)", encoded, &roundTripped)
			if roundTripped.ID != ev.ID || roundTripped.Type != ev.Type || !roundTripped.Timestamp.Equal(ev.Timestamp) {
				t.Fatalf("%s round-trip mismatch: got %+v want %+v", tc.file, roundTripped, ev)
			}

			assertDroppingRequiredKeyFails(t, tc.file, raw, "type", func(b []byte) error {
				return validateRequiredKeys(b, tc.required)
			})
		})
	}
}

func TestOpenAPIFixtures_MessageCreatedWithMentionsRoundTrip(t *testing.T) {
	raw := []byte(`{
		"id": 99,
		"timestamp": "2026-12-26T01:00:00Z",
		"type": "message_created",
		"channel_id": "general",
		"room_name": "mumbo-general",
		"identity": "alice",
		"message": {
			"id": "msg-2001",
			"seq": 50,
			"client_msg_id": "00000000-0000-4000-8000-000000000099",
			"scope": "channel",
			"channel_id": "general",
			"sender_identity": "alice",
			"body": "Heads up @bob @all",
			"format": "plain",
			"mention_identities": ["bob", "carol"],
			"mention_all": true,
			"created_at": "2026-12-26T01:00:00Z"
		}
	}`)

	var ev PublicEvent
	decodeStrictJSON(t, "sse_message_created_mentions", raw, &ev)
	if ev.Message == nil || !ev.Message.MentionAll || len(ev.Message.MentionIdentities) != 2 || ev.Message.MentionIdentities[0] != "bob" {
		t.Fatalf("unexpected decoded mentions: %+v", ev.Message)
	}

	encoded, err := json.Marshal(ev)
	if err != nil {
		t.Fatalf("marshal mention event: %v", err)
	}
	var roundTripped PublicEvent
	decodeStrictJSON(t, "sse_message_created_mentions (round-trip)", encoded, &roundTripped)
	if roundTripped.Message == nil || !roundTripped.Message.MentionAll ||
		len(roundTripped.Message.MentionIdentities) != 2 ||
		roundTripped.Message.MentionIdentities[0] != "bob" ||
		roundTripped.Message.MentionIdentities[1] != "carol" {
		t.Fatalf("mention event round-trip mismatch: %+v", roundTripped.Message)
	}
}

func TestOpenAPIFixtures_DirectConversationsAndEventRoundTrip(t *testing.T) {
	inboxRaw := []byte(`{
		"conversations": [
			{
				"peer_identity": "bob",
				"peer_display_name": "Bob",
				"peer_has_avatar": true,
				"peer_avatar_etag": "abc123",
				"last_message_id": "msg-3001",
				"last_message_seq": 77,
				"last_message_preview": "hey there",
				"last_message_sender_identity": "bob",
				"last_message_at": "2026-12-26T01:30:00Z",
				"unread_count": 2
			}
		]
	}`)
	var inbox directConversationListResponse
	decodeStrictJSON(t, "direct_conversation_list", inboxRaw, &inbox)
	if len(inbox.Conversations) != 1 || inbox.Conversations[0].PeerIdentity != "bob" || !inbox.Conversations[0].PeerHasAvatar || inbox.Conversations[0].UnreadCount != 2 {
		t.Fatalf("unexpected decoded inbox: %+v", inbox)
	}
	encodedInbox, err := json.Marshal(inbox)
	if err != nil {
		t.Fatalf("marshal inbox: %v", err)
	}
	var roundTrippedInbox directConversationListResponse
	decodeStrictJSON(t, "direct_conversation_list (round-trip)", encodedInbox, &roundTrippedInbox)
	if len(roundTrippedInbox.Conversations) != 1 || roundTrippedInbox.Conversations[0].LastMessageID != "msg-3001" {
		t.Fatalf("inbox round-trip mismatch: %+v", roundTrippedInbox)
	}

	evRaw := []byte(`{
		"id": 0,
		"timestamp": "2026-12-26T01:30:00Z",
		"type": "direct_message_created",
		"identity": "alice",
		"message": {
			"id": "msg-3002",
			"seq": 78,
			"client_msg_id": "00000000-0000-4000-8000-000000000102",
			"scope": "direct",
			"sender_identity": "alice",
			"recipient_identity": "bob",
			"body": "private ping",
			"format": "plain",
			"created_at": "2026-12-26T01:30:00Z"
		}
	}`)
	var ev PublicEvent
	decodeStrictJSON(t, "sse_direct_message_created", evRaw, &ev)
	if ev.ID != 0 || ev.Type != PublicEventDirectMessageCreated || ev.Identity != "alice" ||
		ev.Message == nil || ev.Message.Scope != "direct" || ev.Message.RecipientIdentity != "bob" {
		t.Fatalf("unexpected decoded direct_message_created event: %+v", ev)
	}
	encodedEv, err := json.Marshal(ev)
	if err != nil {
		t.Fatalf("marshal direct_message_created event: %v", err)
	}
	var roundTrippedEv PublicEvent
	decodeStrictJSON(t, "sse_direct_message_created (round-trip)", encodedEv, &roundTrippedEv)
	if roundTrippedEv.ID != 0 || roundTrippedEv.Type != PublicEventDirectMessageCreated || roundTrippedEv.Message == nil || roundTrippedEv.Message.ID != "msg-3002" {
		t.Fatalf("direct_message_created round-trip mismatch: %+v", roundTrippedEv)
	}
}

func TestOpenAPIFixtures_RetentionSchemasRoundTrip(t *testing.T) {
	// ServerInfo with optional retention_policy.
	srvRaw := []byte(`{
		"name": "Mumbo",
		"version": "0.1.0",
		"protocol_version": "1",
		"livekit_url": "ws://localhost:7880",
		"root_channel_id": "root",
		"channel_count": 3,
		"mcp_endpoint": "/mcp",
		"server_loopback_enabled": true,
		"retention_policy": {
			"message_retention_seconds": 2592000,
			"attachment_retention_seconds": 2592000,
			"max_retention_seconds": 31536000
		}
	}`)
	var srv serverInfoResponse
	decodeStrictJSON(t, "server_info_with_retention", srvRaw, &srv)
	if srv.RetentionPolicy == nil || srv.RetentionPolicy.MessageRetentionSeconds != 2592000 || srv.RetentionPolicy.MaxRetentionSeconds != 31536000 {
		t.Fatalf("unexpected ServerInfo retention_policy: %+v", srv.RetentionPolicy)
	}

	// AdminRetentionResponse with last_sweep null and non-null.
	retNullRaw := []byte(`{
		"message_retention_seconds": 2592000,
		"attachment_retention_seconds": 2592000,
		"min_retention_seconds": 3600,
		"max_retention_seconds": 31536000,
		"message_cleanup_interval_seconds": 900,
		"attachment_cleanup_interval_seconds": 300,
		"source": "default",
		"last_sweep": null
	}`)
	var retNull adminRetentionResponse
	decodeStrictJSON(t, "admin_retention_null_sweep", retNullRaw, &retNull)
	if retNull.LastSweep != nil || retNull.Source != "default" {
		t.Fatalf("unexpected null-sweep retention response: %+v", retNull)
	}

	retPopulatedRaw := []byte(`{
		"message_retention_seconds": 86400,
		"attachment_retention_seconds": 43200,
		"min_retention_seconds": 3600,
		"max_retention_seconds": 31536000,
		"message_cleanup_interval_seconds": 900,
		"attachment_cleanup_interval_seconds": 300,
		"source": "admin",
		"updated_at": "2026-12-26T01:00:00Z",
		"updated_by": "ops-admin",
		"last_sweep": {
			"purged_messages": 12,
			"purged_attachments": 4,
			"freed_bytes": 102400,
			"swept_at": "2026-12-26T01:05:00Z"
		}
	}`)
	var retPop adminRetentionResponse
	decodeStrictJSON(t, "admin_retention_populated", retPopulatedRaw, &retPop)
	if retPop.LastSweep == nil || retPop.LastSweep.PurgedMessages != 12 || retPop.LastSweep.PurgedAttachments != 4 || retPop.LastSweep.FreedBytes != 102400 {
		t.Fatalf("unexpected populated retention response: %+v", retPop)
	}
	encodedRet, err := json.Marshal(retPop)
	if err != nil {
		t.Fatalf("marshal admin retention: %v", err)
	}
	var retRoundTrip adminRetentionResponse
	decodeStrictJSON(t, "admin_retention_populated (round-trip)", encodedRet, &retRoundTrip)
	if retRoundTrip.LastSweep == nil || retRoundTrip.LastSweep.FreedBytes != 102400 {
		t.Fatalf("retention round-trip mismatch: %+v", retRoundTrip)
	}

	// AdminRetentionPatchRequest.
	patchRaw := []byte(`{"message_retention_seconds": 86400, "attachment_retention_seconds": 43200}`)
	var patch adminRetentionPatchRequest
	decodeStrictJSON(t, "admin_retention_patch", patchRaw, &patch)
	if patch.MessageRetentionSeconds == nil || *patch.MessageRetentionSeconds != 86400 {
		t.Fatalf("unexpected patch request: %+v", patch)
	}

	// AdminRetentionSweepResponse.
	sweepRaw := []byte(`{"purged_messages": 5, "purged_attachments": 2, "freed_bytes": 2048, "swept_at": "2026-12-26T01:05:00Z"}`)
	var sweep adminRetentionSweepResponse
	decodeStrictJSON(t, "admin_retention_sweep", sweepRaw, &sweep)
	if sweep.PurgedMessages != 5 || sweep.PurgedAttachments != 2 || sweep.FreedBytes != 2048 {
		t.Fatalf("unexpected sweep response: %+v", sweep)
	}
}

func TestOpenAPIFixtures_TypingSchemasRoundTrip(t *testing.T) {
	// SetTypingRequest: empty, true, false.
	for _, tc := range []struct {
		name string
		raw  string
		want *bool
	}{
		{name: "set_typing_empty", raw: `{}`, want: nil},
		{name: "set_typing_true", raw: `{"is_typing":true}`, want: boolPtr(true)},
		{name: "set_typing_false", raw: `{"is_typing":false}`, want: boolPtr(false)},
	} {
		var req setTypingRequest
		decodeStrictJSON(t, tc.name, []byte(tc.raw), &req)
		if (req.IsTyping == nil) != (tc.want == nil) || (req.IsTyping != nil && *req.IsTyping != *tc.want) {
			t.Fatalf("%s mismatch: got %v want %v", tc.name, req.IsTyping, tc.want)
		}
		encoded, err := json.Marshal(req)
		if err != nil {
			t.Fatalf("marshal %s: %v", tc.name, err)
		}
		var roundTripped setTypingRequest
		decodeStrictJSON(t, tc.name+" (round-trip)", encoded, &roundTripped)
		if (roundTripped.IsTyping == nil) != (req.IsTyping == nil) || (roundTripped.IsTyping != nil && *roundTripped.IsTyping != *req.IsTyping) {
			t.Fatalf("%s round-trip mismatch: got %v want %v", tc.name, roundTripped.IsTyping, req.IsTyping)
		}
	}

	// TypingStatusResponse (channel active + direct stopped).
	statusReqKeys := []string{"scope", "identity", "is_typing"}
	chStatusRaw := []byte(`{
		"scope": "channel",
		"channel_id": "general",
		"identity": "alice",
		"is_typing": true,
		"expires_at": "2026-12-26T08:00:06Z"
	}`)
	assertRequiredJSONKeys(t, "typing_status_channel", chStatusRaw, statusReqKeys)
	var chStatus typingStatusResponse
	decodeStrictJSON(t, "typing_status_channel", chStatusRaw, &chStatus)
	if chStatus.Scope != "channel" || chStatus.ChannelID != "general" || !chStatus.IsTyping || chStatus.ExpiresAt == nil {
		t.Fatalf("unexpected channel typing status: %+v", chStatus)
	}
	chStatusEnc, err := json.Marshal(chStatus)
	if err != nil {
		t.Fatalf("marshal channel typing status: %v", err)
	}
	var chStatusRT typingStatusResponse
	decodeStrictJSON(t, "typing_status_channel (round-trip)", chStatusEnc, &chStatusRT)
	if chStatusRT.Scope != chStatus.Scope || chStatusRT.ChannelID != chStatus.ChannelID || chStatusRT.ExpiresAt == nil || !chStatusRT.ExpiresAt.Equal(*chStatus.ExpiresAt) {
		t.Fatalf("channel typing status round-trip mismatch: %+v", chStatusRT)
	}
	assertDroppingRequiredKeyFails(t, "typing_status_channel", chStatusRaw, "is_typing", func(b []byte) error {
		return validateRequiredKeys(b, statusReqKeys)
	})

	dmStatusRaw := []byte(`{
		"scope": "direct",
		"peer_identity": "bob",
		"identity": "alice",
		"is_typing": false
	}`)
	assertRequiredJSONKeys(t, "typing_status_direct", dmStatusRaw, statusReqKeys)
	var dmStatus typingStatusResponse
	decodeStrictJSON(t, "typing_status_direct", dmStatusRaw, &dmStatus)
	if dmStatus.Scope != "direct" || dmStatus.PeerIdentity != "bob" || dmStatus.IsTyping || dmStatus.ExpiresAt != nil {
		t.Fatalf("unexpected direct typing status: %+v", dmStatus)
	}
	dmStatusEnc, err := json.Marshal(dmStatus)
	if err != nil {
		t.Fatalf("marshal direct typing status: %v", err)
	}
	if bytes.Contains(dmStatusEnc, []byte("expires_at")) {
		t.Fatalf("expected expires_at omitted when is_typing=false, got %s", dmStatusEnc)
	}

	// TypingUpdatedEvent (channel & direct, id: 0).
	evReqKeys := []string{"id", "timestamp", "type", "typing"}
	payloadReqKeys := []string{"scope", "identity", "is_typing", "updated_at"}

	chEvRaw := []byte(`{
		"id": 0,
		"timestamp": "2026-12-26T08:00:00Z",
		"type": "typing_updated",
		"channel_id": "general",
		"room_name": "mumbo-general",
		"identity": "alice",
		"typing": {
			"scope": "channel",
			"identity": "alice",
			"channel_id": "general",
			"is_typing": true,
			"expires_at": "2026-12-26T08:00:06Z",
			"updated_at": "2026-12-26T08:00:00Z",
			"display_name": "Alice",
			"has_avatar": true,
			"avatar_etag": "etag-alice"
		}
	}`)
	assertRequiredJSONKeys(t, "sse_typing_updated_channel", chEvRaw, evReqKeys)
	var chEv PublicEvent
	decodeStrictJSON(t, "sse_typing_updated_channel", chEvRaw, &chEv)
	if chEv.ID != 0 || chEv.Type != PublicEventTypingUpdated || chEv.Typing == nil || chEv.Typing.Scope != "channel" || !chEv.Typing.IsTyping || chEv.Typing.ExpiresAt == nil || chEv.Typing.AvatarETag != "etag-alice" {
		t.Fatalf("unexpected channel typing_updated event: %+v", chEv)
	}
	chEvEnc, err := json.Marshal(chEv)
	if err != nil {
		t.Fatalf("marshal channel typing_updated event: %v", err)
	}
	var chEvRT PublicEvent
	decodeStrictJSON(t, "sse_typing_updated_channel (round-trip)", chEvEnc, &chEvRT)
	if chEvRT.ID != 0 || chEvRT.Typing == nil || chEvRT.Typing.DisplayName != "Alice" || !chEvRT.Typing.HasAvatar {
		t.Fatalf("channel typing_updated round-trip mismatch: %+v", chEvRT)
	}
	chPayloadBytes, _ := json.Marshal(chEv.Typing)
	assertRequiredJSONKeys(t, "typing_updated_payload_channel", chPayloadBytes, payloadReqKeys)
	assertDroppingRequiredKeyFails(t, "typing_updated_payload_channel", chPayloadBytes, "updated_at", func(b []byte) error {
		return validateRequiredKeys(b, payloadReqKeys)
	})

	dmEvRaw := []byte(`{
		"id": 0,
		"timestamp": "2026-12-26T08:00:00Z",
		"type": "typing_updated",
		"identity": "alice",
		"typing": {
			"scope": "direct",
			"identity": "alice",
			"peer_identity": "bob",
			"is_typing": false,
			"updated_at": "2026-12-26T08:00:00Z"
		}
	}`)
	assertRequiredJSONKeys(t, "sse_typing_updated_direct", dmEvRaw, evReqKeys)
	var dmEv PublicEvent
	decodeStrictJSON(t, "sse_typing_updated_direct", dmEvRaw, &dmEv)
	if dmEv.ID != 0 || dmEv.Type != PublicEventTypingUpdated || dmEv.Typing == nil || dmEv.Typing.Scope != "direct" || dmEv.Typing.PeerIdentity != "bob" || dmEv.Typing.IsTyping || dmEv.Typing.ExpiresAt != nil {
		t.Fatalf("unexpected direct typing_updated event: %+v", dmEv)
	}
	dmEvEnc, err := json.Marshal(dmEv)
	if err != nil {
		t.Fatalf("marshal direct typing_updated event: %v", err)
	}
	var dmEvRT PublicEvent
	decodeStrictJSON(t, "sse_typing_updated_direct (round-trip)", dmEvEnc, &dmEvRT)
	if dmEvRT.ID != 0 || dmEvRT.Typing == nil || dmEvRT.Typing.PeerIdentity != "bob" || dmEvRT.Typing.ExpiresAt != nil {
		t.Fatalf("direct typing_updated round-trip mismatch: %+v", dmEvRT)
	}
}

func boolPtr(v bool) *bool { return &v }
