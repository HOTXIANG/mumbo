package mcp

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	lkproto "github.com/livekit/protocol/livekit"

	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/observability"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type fakeRoomMgr struct {
	participants     map[string][]livekit.ParticipantSnapshot
	moveErr          error
	rpcAck           string
	lastMetadata     string
	lastMuteState    bool
	kicked           []string
	updatedSubs      bool
	ensuredRooms     []string
	deletedRooms     []string
	egressList       []livekit.EgressSnapshot
	ingressList      []livekit.IngressSnapshot
	dispatches       []livekit.AgentDispatchSnapshot
	lastRPCMethod    string
	lastCanSubscribe bool
}

func (f *fakeRoomMgr) EnsureRoom(_ context.Context, roomName string, _ int) error {
	f.ensuredRooms = append(f.ensuredRooms, roomName)
	return nil
}
func (f *fakeRoomMgr) DeleteRoom(_ context.Context, roomName string) error {
	f.deletedRooms = append(f.deletedRooms, roomName)
	return nil
}
func (f *fakeRoomMgr) ListRooms(_ context.Context) ([]livekit.RoomSnapshot, error) {
	out := make([]livekit.RoomSnapshot, 0, len(f.participants))
	for name, list := range f.participants {
		out = append(out, livekit.RoomSnapshot{Name: name, NumParticipants: uint32(len(list)), Metadata: f.lastMetadata})
	}
	return out, nil
}
func (f *fakeRoomMgr) ListParticipants(_ context.Context, roomName string) ([]livekit.ParticipantSnapshot, error) {
	return f.participants[roomName], nil
}
func (f *fakeRoomMgr) RemoveParticipant(_ context.Context, _, identity string) error {
	f.kicked = append(f.kicked, identity)
	return nil
}
func (f *fakeRoomMgr) MutePublishedTrack(_ context.Context, _, _, _ string, muted bool) error {
	f.lastMuteState = muted
	return nil
}
func (f *fakeRoomMgr) UpdateParticipant(_ context.Context, req livekit.UpdateParticipantRequest) (*livekit.ParticipantSnapshot, error) {
	if req.Permission != nil && req.Permission.CanSubscribe != nil {
		f.lastCanSubscribe = *req.Permission.CanSubscribe
	}
	return &livekit.ParticipantSnapshot{Identity: req.Identity, RoomName: req.RoomName}, nil
}
func (f *fakeRoomMgr) MoveParticipant(_ context.Context, _, _, _ string) error {
	return f.moveErr
}
func (f *fakeRoomMgr) PerformRpc(_ context.Context, _, _, method, payload string, _ uint32) (string, error) {
	f.lastRPCMethod = method
	var p livekit.ChannelSwitchPayload
	_ = json.Unmarshal([]byte(payload), &p)
	if f.rpcAck != "" {
		return f.rpcAck, nil
	}
	raw, _ := json.Marshal(livekit.ChannelSwitchAck{RequestID: p.RequestID, Accepted: true})
	return string(raw), nil
}
func (f *fakeRoomMgr) UpdateRoomMetadata(_ context.Context, roomName, metadata string) (*livekit.RoomSnapshot, error) {
	f.lastMetadata = metadata
	return &livekit.RoomSnapshot{Name: roomName, Metadata: metadata}, nil
}
func (f *fakeRoomMgr) UpdateSubscriptions(_ context.Context, _, _ string, _ []string, _ bool) error {
	f.updatedSubs = true
	return nil
}
func (f *fakeRoomMgr) SendData(_ context.Context, _ string, _ []byte, _ lkproto.DataPacket_Kind, _ string, _ []string) error {
	return nil
}
func (f *fakeRoomMgr) StartRoomCompositeEgress(_ context.Context, req livekit.StartRoomCompositeEgressRequest) (*livekit.EgressSnapshot, error) {
	snap := livekit.EgressSnapshot{EgressID: "eg-1", RoomName: req.RoomName, Status: "active"}
	f.egressList = append(f.egressList, snap)
	return &snap, nil
}
func (f *fakeRoomMgr) StopEgress(_ context.Context, egressID string) (*livekit.EgressSnapshot, error) {
	return &livekit.EgressSnapshot{EgressID: egressID, RoomName: "mumbo-root", Status: "complete"}, nil
}
func (f *fakeRoomMgr) ListEgress(_ context.Context, _ string, _ bool) ([]livekit.EgressSnapshot, error) {
	return f.egressList, nil
}
func (f *fakeRoomMgr) CreateIngress(_ context.Context, req livekit.CreateIngressRequest) (*livekit.IngressSnapshot, error) {
	snap := livekit.IngressSnapshot{
		IngressID:           "in-1",
		Name:                req.Name,
		InputType:           req.InputType,
		RoomName:            req.RoomName,
		ParticipantIdentity: req.ParticipantIdentity,
		HasStreamKey:        true,
	}
	f.ingressList = append(f.ingressList, snap)
	return &snap, nil
}
func (f *fakeRoomMgr) ListIngress(_ context.Context, _ string) ([]livekit.IngressSnapshot, error) {
	return f.ingressList, nil
}
func (f *fakeRoomMgr) DeleteIngress(_ context.Context, ingressID string) (*livekit.IngressSnapshot, error) {
	return &livekit.IngressSnapshot{IngressID: ingressID, RoomName: "mumbo-root"}, nil
}
func (f *fakeRoomMgr) CreateDispatch(_ context.Context, req livekit.AgentDispatchRequest) (*livekit.AgentDispatchSnapshot, error) {
	snap := livekit.AgentDispatchSnapshot{ID: "ad-1", RoomName: req.RoomName, AgentName: req.AgentName}
	f.dispatches = append(f.dispatches, snap)
	return &snap, nil
}
func (f *fakeRoomMgr) ListDispatch(_ context.Context, _ string) ([]livekit.AgentDispatchSnapshot, error) {
	return f.dispatches, nil
}
func (f *fakeRoomMgr) DeleteDispatch(_ context.Context, _, _ string) error {
	return nil
}

type fakeHealthChecker struct{}

func (fakeHealthChecker) Check(_ context.Context) observability.ReadinessReport {
	return observability.ReadinessReport{
		Status:     observability.StatusOK,
		Ready:      true,
		CheckedAt:  time.Now().UTC(),
		Components: map[string]observability.ComponentHealth{"persistence": {Status: observability.StatusOK, Ready: true}},
	}
}

func callToolJSON(t *testing.T, srv *Server, name string, args map[string]any) CallToolResult {
	t.Helper()
	rawArgs, _ := json.Marshal(args)
	req, _ := json.Marshal(map[string]any{
		"jsonrpc": "2.0",
		"id":      1,
		"method":  "tools/call",
		"params": map[string]any{
			"name":      name,
			"arguments": json.RawMessage(rawArgs),
		},
	})
	resp, ok := callRPC(t, srv, string(req))
	if !ok || resp.Error != nil {
		t.Fatalf("tools/call %s RPC failed: ok=%v err=%+v", name, ok, resp.Error)
	}
	raw, _ := json.Marshal(resp.Result)
	var res CallToolResult
	if err := json.Unmarshal(raw, &res); err != nil {
		t.Fatalf("unmarshal CallToolResult for %s: %v", name, err)
	}
	return res
}

func TestAdminToolsDisabledGating(t *testing.T) {
	cfg := config.Config{
		LiveKitURL:         "ws://127.0.0.1:7880",
		LiveKitAPIKey:      "devkey",
		LiveKitAPISecret:   "secret-do-not-leak",
		ServerName:         "Mumbo",
		ServerVersion:      "0.1.0",
		ProtocolVersion:    "1",
		TokenTTL:           time.Hour,
		MCPEnabled:         true,
		MCPPath:            "/mcp",
		MCPAllowDebugTools: false,
		MCPAllowAdminTools: false,
	}
	minter, _ := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	srv := NewMumboServer(cfg, channel.NewStore(), minter, events.NewLog(64), events.NewPresenceStore())

	resp, _ := callRPC(t, srv, `{"jsonrpc":"2.0","id":1,"method":"tools/list"}`)
	raw, _ := json.Marshal(resp.Result)
	var tl ToolsListResult
	_ = json.Unmarshal(raw, &tl)
	if len(tl.Tools) != 28 {
		t.Fatalf("expected 28 core tools when admin & debug disabled, got %d", len(tl.Tools))
	}

	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_bans","arguments":{}}}`)
	if resp.Error == nil || resp.Error.Code != ErrCodeMethodNotFound {
		t.Fatalf("expected method not found for gated admin tool, got %+v", resp)
	}

	for _, dmTool := range []string{
		"list_direct_conversations",
		"list_direct_messages",
		"search_direct_messages",
		"send_direct_message",
		"update_direct_message",
		"delete_direct_message",
		"add_direct_reaction",
		"remove_direct_reaction",
		"get_direct_read_cursor",
		"set_direct_read_cursor",
		"set_direct_typing",
	} {
		resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":9,"method":"tools/call","params":{"name":"`+dmTool+`","arguments":{}}}`)
		if resp.Error == nil || resp.Error.Code != ErrCodeMethodNotFound {
			t.Fatalf("expected method not found for gated DM tool %s, got %+v", dmTool, resp)
		}
	}

	for _, identityAdminTool := range []string{
		"list_roles",
		"get_role",
		"create_role",
		"update_role",
		"delete_role",
		"get_channel_role_overrides",
		"set_channel_role_overrides",
		"list_users",
		"get_user",
		"create_user",
		"update_user",
		"delete_user",
		"update_user_profile",
		"delete_user_avatar",
		"reset_user_bio",
		"list_invites",
		"get_invite",
		"create_invite",
		"update_invite",
		"revoke_invite",
		"delete_invite",
	} {
		resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":10,"method":"tools/call","params":{"name":"`+identityAdminTool+`","arguments":{}}}`)
		if resp.Error == nil || resp.Error.Code != ErrCodeMethodNotFound {
			t.Fatalf("expected method not found for gated identity admin tool %s, got %+v", identityAdminTool, resp)
		}
	}

	for _, opsAdminTool := range []string{
		"list_live_sessions",
		"get_participant_stats",
		"get_attachment_stats",
		"delete_attachment",
		"get_retention_policy",
		"update_retention_policy",
		"run_retention_sweep",
	} {
		resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":11,"method":"tools/call","params":{"name":"`+opsAdminTool+`","arguments":{}}}`)
		if resp.Error == nil || resp.Error.Code != ErrCodeMethodNotFound {
			t.Fatalf("expected method not found for gated ops admin tool %s, got %+v", opsAdminTool, resp)
		}
	}

	resp, _ = callRPC(t, srv, `{"jsonrpc":"2.0","id":3,"method":"resources/list"}`)
	raw, _ = json.Marshal(resp.Result)
	var rl ResourcesListResult
	_ = json.Unmarshal(raw, &rl)
	if len(rl.Resources) != 5 {
		t.Fatalf("expected 5 resources when admin disabled, got %d", len(rl.Resources))
	}
	for _, r := range rl.Resources {
		if r.URI == "mumbo://server/rbac" || r.URI == "mumbo://server/users" || r.URI == "mumbo://server/invites" || r.URI == "mumbo://server/retention" {
			t.Fatalf("expected admin-gated resource %s to be omitted when admin disabled", r.URI)
		}
	}
}

func TestAdminToolsFullCoverageAndSecurityRules(t *testing.T) {
	cfg := config.Config{
		LiveKitURL:          "ws://127.0.0.1:7880",
		LiveKitAPIKey:       "devkey",
		LiveKitAPISecret:    "super-lk-secret-xyz",
		AdminBootstrapToken: "super-admin-token-xyz",
		MCPAuthToken:        "super-mcp-token-xyz",
		ServerName:          "Mumbo Full",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		MCPEnabled:          true,
		MCPPath:             "/mcp",
		MCPAllowDebugTools:  true,
		MCPAllowAdminTools:  true,
	}
	store := channel.NewStore()
	minter, _ := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	eventLog := events.NewLog(128)
	tracker := presence.NewTracker()
	mcpPres := events.NewPresenceStoreWithBackend(tracker)
	auditStore := audit.NewMemoryStore()
	policyStore := policy.NewMemoryStore()
	fakeRM := &fakeRoomMgr{
		participants: map[string][]livekit.ParticipantSnapshot{
			"mumbo-root": {
				{
					Identity:    "alice",
					Name:        "Alice",
					RoomName:    "mumbo-root",
					AudioTracks: []livekit.TrackSnapshot{{SID: "TR_1", Type: "audio"}},
				},
			},
		},
		moveErr: livekit.ErrUnsupportedRPC,
	}
	srv := NewMumboServer(cfg, store, minter, eventLog, mcpPres)
	srv.SetDependencies(Dependencies{
		Rooms:           fakeRM,
		Egress:          fakeRM,
		Ingress:         fakeRM,
		Agents:          fakeRM,
		Policy:          policyStore,
		Audit:           auditStore,
		Health:          fakeHealthChecker{},
		PresenceTracker: tracker,
		WebhookDiag: func() any {
			return map[string]any{"received": 3, "verified": 3, "rejected_signature": 0}
		},
		StartedAt: time.Now().UTC().Add(-10 * time.Second),
	})

	// Create E2EE channel + update_channel.
	chRes := callToolJSON(t, srv, "create_channel", map[string]any{
		"name":               "Encrypted Lounge",
		"audio_profile":      "music_hifi",
		"allow_screen_share": true,
		"allow_video":        true,
		"e2ee_enabled":       true,
		"e2ee_mode":          "sframe_shared_key",
	})
	if chRes.IsError {
		t.Fatalf("create_channel E2EE failed: %+v", chRes)
	}
	var e2eeCh channel.Channel
	_ = json.Unmarshal([]byte(chRes.Content[0].Text), &e2eeCh)
	if !e2eeCh.E2EEEnabled || e2eeCh.AudioProfile != "music_hifi" {
		t.Fatalf("unexpected E2EE channel: %+v", e2eeCh)
	}
	updRes := callToolJSON(t, srv, "update_channel", map[string]any{"id": e2eeCh.ID, "description": "Updated"})
	if updRes.IsError || !strings.Contains(updRes.Content[0].Text, "Updated") {
		t.Fatalf("update_channel failed: %+v", updRes)
	}

	// E2EE fail-closed checks: privileged agent/recorder token, start_egress, create_ingress, create_agent_dispatch.
	if res := callToolJSON(t, srv, "mint_privileged_token", map[string]any{"channel_id": e2eeCh.ID, "identity": "bot", "agent": true}); !res.IsError || !strings.Contains(res.Content[0].Text, "e2ee_incompatible_grant") {
		t.Fatalf("expected E2EE rejection for agent token, got %+v", res)
	}
	if res := callToolJSON(t, srv, "start_egress", map[string]any{"room_name": e2eeCh.RoomName()}); !res.IsError || !strings.Contains(res.Content[0].Text, "e2ee_recording_forbidden") {
		t.Fatalf("expected E2EE rejection for start_egress, got %+v", res)
	}
	ingressCountBefore := len(fakeRM.ingressList)
	if res := callToolJSON(t, srv, "create_ingress", map[string]any{"input_type": "WHIP_INPUT", "room_name": e2eeCh.RoomName(), "participant_identity": "whip-bot"}); !res.IsError || !strings.Contains(res.Content[0].Text, "e2ee_ingress_forbidden") {
		t.Fatalf("expected E2EE rejection for create_ingress, got %+v", res)
	}
	if len(fakeRM.ingressList) != ingressCountBefore {
		t.Fatalf("expected CreateIngress NOT to be called on E2EE room")
	}
	if res := callToolJSON(t, srv, "create_agent_dispatch", map[string]any{"channel_id": e2eeCh.ID, "agent_name": "assistant"}); !res.IsError || !strings.Contains(res.Content[0].Text, "e2ee_agent_forbidden") {
		t.Fatalf("expected E2EE rejection for agent dispatch, got %+v", res)
	}

	// Non-E2EE privileged token & egress/ingress.
	privRes := callToolJSON(t, srv, "mint_privileged_token", map[string]any{"channel_id": "root", "identity": "mod", "hidden": true})
	if privRes.IsError {
		t.Fatalf("mint_privileged_token failed: %+v", privRes)
	}
	var tok struct {
		Token string `json:"token"`
	}
	_ = json.Unmarshal([]byte(privRes.Content[0].Text), &tok)

	egRes := callToolJSON(t, srv, "start_egress", map[string]any{"room_name": "mumbo-root", "audio_only": true})
	if egRes.IsError || !strings.Contains(fakeRM.lastMetadata, `"mumbo.recording":true`) {
		t.Fatalf("start_egress failed: %+v meta=%s", egRes, fakeRM.lastMetadata)
	}
	if res := callToolJSON(t, srv, "list_egress", map[string]any{}); res.IsError {
		t.Fatalf("list_egress failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "stop_egress", map[string]any{"egress_id": "eg-1"}); res.IsError {
		t.Fatalf("stop_egress failed: %+v", res)
	}

	inRes := callToolJSON(t, srv, "create_ingress", map[string]any{"input_type": "RTMP_INPUT", "room_name": "mumbo-root", "participant_identity": "stream-bot"})
	if inRes.IsError || !strings.Contains(inRes.Content[0].Text, `"has_stream_key": true`) {
		t.Fatalf("create_ingress failed: %+v", inRes)
	}
	if res := callToolJSON(t, srv, "list_ingress", map[string]any{}); res.IsError {
		t.Fatalf("list_ingress failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "delete_ingress", map[string]any{"ingress_id": "in-1"}); res.IsError {
		t.Fatalf("delete_ingress failed: %+v", res)
	}

	// Room moderation: mute -> deafen -> reject unmute while deafened -> undeafen restores mute -> RPC move fallback.
	if res := callToolJSON(t, srv, "list_rooms", map[string]any{}); res.IsError {
		t.Fatalf("list_rooms failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "list_room_participants", map[string]any{"room_name": "mumbo-root"}); res.IsError {
		t.Fatalf("list_room_participants failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "mute_participant", map[string]any{"room_name": "mumbo-root", "identity": "alice", "muted": true}); res.IsError {
		t.Fatalf("mute_participant failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "deafen_participant", map[string]any{"room_name": "mumbo-root", "identity": "alice", "deafened": true}); res.IsError {
		t.Fatalf("deafen_participant failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "mute_participant", map[string]any{"room_name": "mumbo-root", "identity": "alice", "muted": false}); !res.IsError {
		t.Fatalf("expected conflict unmuting deafened participant")
	}
	undeaf := callToolJSON(t, srv, "deafen_participant", map[string]any{"room_name": "mumbo-root", "identity": "alice", "deafened": false})
	if undeaf.IsError || !strings.Contains(undeaf.Content[0].Text, `"muted": true`) {
		t.Fatalf("expected undeafen to restore prior mute=true, got %+v", undeaf)
	}
	moveRes := callToolJSON(t, srv, "move_participant", map[string]any{"room_name": "mumbo-root", "identity": "alice", "target_channel_id": e2eeCh.ID})
	if moveRes.IsError || !strings.Contains(moveRes.Content[0].Text, livekit.MoveModeRPCSwitch) {
		t.Fatalf("expected RPC switch fallback move, got %+v", moveRes)
	}
	if res := callToolJSON(t, srv, "update_room_metadata", map[string]any{"room_name": "mumbo-root", "metadata": `{"topic":"test"}`}); res.IsError {
		t.Fatalf("update_room_metadata failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "update_participant_subscriptions", map[string]any{"room_name": "mumbo-root", "identity": "alice", "track_sids": []string{"TR_1"}, "subscribe": false}); res.IsError {
		t.Fatalf("update_participant_subscriptions failed: %+v", res)
	}
	// The hidden ADR-0009 server mixer is never a moderation or token target.
	for _, tc := range []struct {
		tool string
		args map[string]any
	}{
		{"kick_participant", map[string]any{"room_name": "mumbo-root", "identity": "mumbo-mixer"}},
		{"mute_participant", map[string]any{"room_name": "mumbo-root", "identity": "MUMBO-MIXER", "muted": true}},
		{"deafen_participant", map[string]any{"room_name": "mumbo-root", "identity": "mumbo-mixer", "deafened": true}},
		{"move_participant", map[string]any{"room_name": "mumbo-root", "identity": "mumbo-mixer", "target_channel_id": e2eeCh.ID}},
		{"mint_privileged_token", map[string]any{"channel_id": "root", "identity": "mumbo-mixer"}},
		{"update_participant_subscriptions", map[string]any{"room_name": "mumbo-root", "identity": "mumbo-mixer", "track_sids": []string{"TR_1"}, "subscribe": false}},
	} {
		if res := callToolJSON(t, srv, tc.tool, tc.args); !res.IsError || !strings.Contains(res.Content[0].Text, "reserved_identity") {
			t.Fatalf("%s must reject mumbo-mixer, got %+v", tc.tool, res)
		}
	}
	if res := callToolJSON(t, srv, "kick_participant", map[string]any{"room_name": "mumbo-root", "identity": "alice"}); res.IsError {
		t.Fatalf("kick_participant failed: %+v", res)
	}

	// Policy CRUD & enforcement on mint_join_token.
	banRes := callToolJSON(t, srv, "create_ban", map[string]any{"identity": "mallory", "reason": "spam"})
	if banRes.IsError {
		t.Fatalf("create_ban failed: %+v", banRes)
	}
	var banOut struct {
		Ban policy.Ban `json:"ban"`
	}
	_ = json.Unmarshal([]byte(banRes.Content[0].Text), &banOut)
	if res := callToolJSON(t, srv, "mint_join_token", map[string]any{"channel_id": "root", "identity": "mallory"}); !res.IsError || !strings.Contains(res.Content[0].Text, "banned") {
		t.Fatalf("expected banned rejection on mint_join_token, got %+v", res)
	}
	if res := callToolJSON(t, srv, "get_ban", map[string]any{"id": banOut.Ban.ID}); res.IsError {
		t.Fatalf("get_ban failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "update_ban", map[string]any{"id": banOut.Ban.ID, "reason": "updated"}); res.IsError {
		t.Fatalf("update_ban failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "delete_ban", map[string]any{"id": banOut.Ban.ID}); res.IsError {
		t.Fatalf("delete_ban failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "set_allowlist_mode", map[string]any{"mode": "enforce"}); res.IsError {
		t.Fatalf("set_allowlist_mode failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "mint_join_token", map[string]any{"channel_id": "root", "identity": "bob"}); !res.IsError || !strings.Contains(res.Content[0].Text, "not_allowlisted") {
		t.Fatalf("expected allowlist rejection, got %+v", res)
	}
	if res := callToolJSON(t, srv, "upsert_allowlist_entry", map[string]any{"identity": "bob", "note": "ok"}); res.IsError {
		t.Fatalf("upsert_allowlist_entry failed: %+v", res)
	}
	if res := callToolJSON(t, srv, "mint_join_token", map[string]any{"channel_id": "root", "identity": "bob"}); res.IsError {
		t.Fatalf("expected allowlisted bob to succeed, got %+v", res)
	}
	if res := callToolJSON(t, srv, "delete_allowlist_entry", map[string]any{"identity": "bob"}); res.IsError {
		t.Fatalf("delete_allowlist_entry failed: %+v", res)
	}

	// Ops & diagnostics + strict secret/JWT redaction check.
	for _, tool := range []string{"get_readiness", "get_overview", "get_redacted_config", "list_audit_log", "get_webhook_diagnostics", "get_mcp_diagnostics"} {
		res := callToolJSON(t, srv, tool, map[string]any{})
		if res.IsError {
			t.Fatalf("%s failed: %+v", tool, res)
		}
		text := res.Content[0].Text
		for _, secret := range []string{"super-lk-secret-xyz", "super-admin-token-xyz", "super-mcp-token-xyz", tok.Token} {
			if secret != "" && strings.Contains(text, secret) {
				t.Fatalf("%s leaked secret/JWT!", tool)
			}
		}
	}
}
