package mcp

import (
	"context"
	"encoding/json"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

func TestMCPChannelPasswordRedactionAndGate(t *testing.T) {
	cfg := config.Config{
		LiveKitURL:         "ws://localhost:7880",
		LiveKitAPIKey:      "devkey",
		LiveKitAPISecret:   "secret-key-at-least-32-bytes-long",
		ServerName:         "Mumbo Test",
		ServerVersion:      "0.1.0-test",
		ProtocolVersion:    "1",
		TokenTTL:           10 * time.Minute,
		MCPEnabled:         true,
		MCPPath:            "/mcp",
		MCPAllowAdminTools: true,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	evLog := events.NewLog(64)
	auditStore := audit.NewMemoryStore()
	srv := NewMumboServer(cfg, store, minter, evLog, events.NewPresenceStore())
	srv.SetDependencies(Dependencies{Audit: auditStore})

	const (
		pw1 = "mcp-secret-one-123"
		pw2 = "mcp-secret-two-456"
	)

	createRes := callToolJSON(t, srv, "create_channel", map[string]any{
		"name":      "MCP Vault",
		"temporary": true,
		"password":  pw1,
	})
	if createRes.IsError {
		t.Fatalf("create_channel failed: %+v", createRes)
	}
	rawCreate := createRes.Content[0].Text
	if strings.Contains(rawCreate, pw1) || strings.Contains(rawCreate, `"password"`) || strings.Contains(rawCreate, `"password_hash"`) {
		t.Fatalf("create_channel leaked password material: %s", rawCreate)
	}
	var created channel.Channel
	if err := json.Unmarshal([]byte(rawCreate), &created); err != nil {
		t.Fatalf("decode created channel: %v", err)
	}
	if !created.HasPassword || !created.Temporary {
		t.Fatalf("expected has_password=true and temporary=true, got %+v", created)
	}

	// mint_join_token enforces password.
	missRes := callToolJSON(t, srv, "mint_join_token", map[string]any{
		"channel_id": created.ID,
		"identity":   "alice",
	})
	if !missRes.IsError || !strings.Contains(missRes.Content[0].Text, "channel_password_required") {
		t.Fatalf("expected channel_password_required, got %+v", missRes)
	}
	wrongRes := callToolJSON(t, srv, "mint_join_token", map[string]any{
		"channel_id": created.ID,
		"identity":   "alice",
		"password":   "nope",
	})
	if !wrongRes.IsError || !strings.Contains(wrongRes.Content[0].Text, "invalid_channel_password") {
		t.Fatalf("expected invalid_channel_password, got %+v", wrongRes)
	}
	okRes := callToolJSON(t, srv, "mint_join_token", map[string]any{
		"channel_id": created.ID,
		"identity":   "alice",
		"password":   pw1,
	})
	if okRes.IsError {
		t.Fatalf("mint_join_token with valid password failed: %+v", okRes)
	}

	// update_channel rotates and clears password cleanly without leaking.
	rotRes := callToolJSON(t, srv, "update_channel", map[string]any{
		"id":       created.ID,
		"password": pw2,
	})
	if rotRes.IsError {
		t.Fatalf("update_channel rotate failed: %+v", rotRes)
	}
	if strings.Contains(rotRes.Content[0].Text, pw2) || strings.Contains(rotRes.Content[0].Text, "password_hash") {
		t.Fatalf("update_channel leaked password material: %s", rotRes.Content[0].Text)
	}
	clearRes := callToolJSON(t, srv, "update_channel", map[string]any{
		"id":             created.ID,
		"clear_password": true,
	})
	if clearRes.IsError {
		t.Fatalf("update_channel clear failed: %+v", clearRes)
	}
	var cleared channel.Channel
	if err := json.Unmarshal([]byte(clearRes.Content[0].Text), &cleared); err != nil {
		t.Fatalf("decode cleared channel: %v", err)
	}
	if cleared.HasPassword {
		t.Fatalf("expected has_password=false after clear")
	}

	evRaw, _ := json.Marshal(evLog.List("", 100))
	auditPage, _ := auditStore.Query(context.Background(), audit.Query{Limit: 100})
	auditRaw, _ := json.Marshal(auditPage.Entries)
	for name, data := range map[string]string{"events": string(evRaw), "audit": string(auditRaw)} {
		if strings.Contains(data, pw1) || strings.Contains(data, pw2) || strings.Contains(data, `"password"`) || strings.Contains(data, `"password_hash"`) {
			t.Fatalf("%s leaked password material: %s", name, data)
		}
	}
}
