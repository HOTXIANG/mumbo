package api

import (
	"bytes"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

func TestChannelAudioProfileAPIAndTokenPreset(t *testing.T) {
	cfg := config.Config{
		ServerName:      "Mumbo Test",
		ServerVersion:   "0.1.0",
		ProtocolVersion: "1",
		LiveKitURL:      "ws://localhost:7880",
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(testAPIKey, testAPISecret, time.Hour)
	if err != nil {
		t.Fatalf("new minter: %v", err)
	}

	ownerOpts, ownerAuth := newChannelOwnerOptions(t)
	h := withChannelOwner(NewHandlerWithOptions(cfg, store, minter, minter, nil, ownerOpts...), ownerAuth)

	// Invalid audio_profile returns 400.
	rec := doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"name":          "Invalid",
		"audio_profile": "krisp_cloud",
	})
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("invalid audio_profile status = %d, want 400: %s", rec.Code, rec.Body.String())
	}

	// Default channel omits or defaults to voice.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"name": "General",
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("create default channel status = %d: %s", rec.Code, rec.Body.String())
	}
	var general channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &general); err != nil {
		t.Fatalf("decode general channel: %v", err)
	}
	if general.AudioProfile != channel.AudioProfileVoice {
		t.Fatalf("default channel audio_profile = %q, want %q", general.AudioProfile, channel.AudioProfileVoice)
	}

	// Explicit music_hifi channel persists and surfaces preset on join token.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"name":          "Jam Room",
		"audio_profile": "music_hifi",
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("create music_hifi channel status = %d: %s", rec.Code, rec.Body.String())
	}
	var jam channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &jam); err != nil {
		t.Fatalf("decode jam channel: %v", err)
	}
	if jam.AudioProfile != channel.AudioProfileMusicHiFi {
		t.Fatalf("jam channel audio_profile = %q, want %q", jam.AudioProfile, channel.AudioProfileMusicHiFi)
	}

	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels/"+jam.ID+"/token", map[string]any{
		"identity": "musician",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("mint token status = %d: %s", rec.Code, rec.Body.String())
	}
	var tokenResp joinTokenResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &tokenResp); err != nil {
		t.Fatalf("decode token response: %v", err)
	}
	if tokenResp.AudioProfile != channel.AudioProfileMusicHiFi {
		t.Fatalf("token audio_profile = %q, want %q", tokenResp.AudioProfile, channel.AudioProfileMusicHiFi)
	}
	if tokenResp.AudioPreset == nil {
		t.Fatal("expected audio_preset on join token response")
	}
	if !tokenResp.AudioPreset.Stereo || tokenResp.AudioPreset.DTX || !tokenResp.AudioPreset.RED {
		t.Fatalf("unexpected music_hifi token preset: %+v", *tokenResp.AudioPreset)
	}
	if tokenResp.AudioPreset.RecommendedNS || tokenResp.AudioPreset.RecommendedAGC {
		t.Fatalf("music_hifi token preset must disable recommended NS/AGC: %+v", *tokenResp.AudioPreset)
	}
}

func TestAdminPatchChannelAudioProfile(t *testing.T) {
	const adminToken = "test-admin-bootstrap-token-value"
	cfg := config.Config{
		ServerName:          "Mumbo Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		LiveKitURL:          "ws://localhost:7880",
		AdminEnabled:        true,
		AdminBootstrapToken: adminToken,
	}
	store := channel.NewStore()
	ch, err := store.Create(channel.CreateRequest{Name: "Lobby"})
	if err != nil {
		t.Fatalf("create lobby: %v", err)
	}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: adminToken,
		CookiePath:     adminauth.SharedCookiePath,
	})
	if err != nil {
		t.Fatalf("new admin service: %v", err)
	}
	minter, err := livekit.NewMinter(testAPIKey, testAPISecret, time.Hour)
	if err != nil {
		t.Fatalf("new minter: %v", err)
	}
	h := NewHandlerWithOptions(cfg, store, minter, minter, nil, WithAdminService(adminSvc))

	raw, err := json.Marshal(map[string]any{"audio_profile": "low_bandwidth"})
	if err != nil {
		t.Fatalf("marshal patch body: %v", err)
	}
	req := httptest.NewRequest(http.MethodPatch, "/api/v1/admin/channels/"+ch.ID, bytes.NewReader(raw))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Authorization", "Bearer "+adminToken)
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("admin patch audio_profile status = %d: %s", rec.Code, rec.Body.String())
	}
	var updated channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &updated); err != nil {
		t.Fatalf("decode updated channel: %v", err)
	}
	if updated.AudioProfile != channel.AudioProfileLowBandwidth {
		t.Fatalf("updated audio_profile = %q, want %q", updated.AudioProfile, channel.AudioProfileLowBandwidth)
	}
}
