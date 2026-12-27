package nodes

import (
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"os"
	"path/filepath"
	"strings"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

type stubRooms struct {
	livekit.RoomManager
	rooms []livekit.RoomSnapshot
	err   error
}

func (s *stubRooms) ListRooms(context.Context) ([]livekit.RoomSnapshot, error) {
	if s.err != nil {
		return nil, s.err
	}
	return s.rooms, nil
}

func signWebhookHeader(t *testing.T, apiKey, apiSecret string, body []byte) string {
	t.Helper()
	sum := sha256.Sum256(body)
	at := auth.NewAccessToken(apiKey, apiSecret).
		SetValidFor(time.Minute).
		SetSha256(base64.StdEncoding.EncodeToString(sum[:]))
	tok, err := at.ToJWT()
	if err != nil {
		t.Fatalf("sign webhook token: %v", err)
	}
	return "Bearer " + tok
}

func TestValidationAndRedaction(t *testing.T) {
	badWS := []string{
		"",
		"http://sfu.example.com",
		"ws://user:pass@sfu.example.com",
		"wss://",
	}
	for _, raw := range badWS {
		if _, err := ValidateWSURL(raw); err == nil {
			t.Errorf("expected ValidateWSURL(%q) to fail", raw)
		}
	}
	gotWS, err := ValidateWSURL("WSS://sfu.example.com:7880/")
	if err != nil || gotWS != "wss://sfu.example.com:7880" {
		t.Fatalf("unexpected ValidateWSURL result: %q err=%v", gotWS, err)
	}

	if _, err := ValidateHTTPURL("public_whip_url", "https://user:secret@whip.example.com"); err == nil {
		t.Fatalf("expected embedded credentials in public_whip_url to fail")
	}
	if _, err := ValidateHTTPURL("api_url", "ws://sfu.example.com"); err == nil {
		t.Fatalf("expected ws scheme in api_url to fail")
	}
	caps, err := NormalizeCapabilities([]string{"STREAM", "voice", "stream"})
	if err != nil || len(caps) != 2 || caps[0] != "voice" || caps[1] != "stream" {
		t.Fatalf("unexpected normalized caps: %v err=%v", caps, err)
	}

	node := MediaNode{
		ID:           "eu-1",
		Name:         "EU West",
		WSURL:        "wss://eu1.example.com",
		APIKey:       "APIKEY123456",
		APISecret:    "super-secret-value-xyz",
		Capabilities: []string{"voice"},
		Enabled:      true,
	}
	rawNodeJSON, err := json.Marshal(node)
	if err != nil {
		t.Fatalf("marshal node: %v", err)
	}
	if strings.Contains(string(rawNodeJSON), "super-secret-value-xyz") || strings.Contains(string(rawNodeJSON), "APIKEY123456") {
		t.Fatalf("MediaNode JSON leaked credentials: %s", string(rawNodeJSON))
	}
	redactedJSON, err := json.Marshal(node.Redact())
	if err != nil {
		t.Fatalf("marshal redacted node: %v", err)
	}
	if strings.Contains(string(redactedJSON), "super-secret-value-xyz") || strings.Contains(string(redactedJSON), "APIKEY123456") {
		t.Fatalf("RedactedNode JSON leaked credentials: %s", string(redactedJSON))
	}
	if !strings.Contains(string(redactedJSON), `"has_api_secret":true`) || !strings.Contains(string(redactedJSON), `"api_key_hint":"****3456"`) {
		t.Fatalf("RedactedNode missing redaction hints: %s", string(redactedJSON))
	}
}

func TestRegistryPersistenceResolutionWebhookAndProbe(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "media_nodes.json")
	persist, err := NewJSONFilePersistence(path)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}

	reg, err := NewRegistry(persist, RegistryOptions{
		TokenTTL: time.Hour,
		ClientFactory: func(n MediaNode) (ClientBundle, error) {
			m, err := livekit.NewMinter(n.APIKey, n.APISecret, time.Hour)
			if err != nil {
				return ClientBundle{}, err
			}
			var rm livekit.RoomManager = &stubRooms{rooms: []livekit.RoomSnapshot{{Name: "mumbo-root"}}}
			if n.ID == "node-err" {
				rm = &stubRooms{err: errors.New("connect failed with secret " + n.APISecret)}
			}
			return ClientBundle{
				Minter:           m,
				Verifier:         m,
				IdentityVerifier: m,
				PreviousVerifier: m,
				Rooms:            rm,
			}, nil
		},
	})
	if err != nil {
		t.Fatalf("NewRegistry: %v", err)
	}

	if err := reg.EnsureDefaultNode(DefaultNodeConfig{
		WSURL:     "ws://default.local:7880",
		APIKey:    "key-default",
		APISecret: "secret-default-0123456789",
	}); err != nil {
		t.Fatalf("EnsureDefaultNode: %v", err)
	}

	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat persisted file: %v", err)
	}
	if perm := info.Mode().Perm(); perm != 0o600 {
		t.Fatalf("expected 0600 permissions, got %o", perm)
	}

	if _, err := reg.Create(CreateRequest{
		ID:           "node-a",
		Name:         "Voice Node A",
		Region:       "us-west",
		WSURL:        "wss://a.example.com",
		APIKey:       "key-node-a",
		APISecret:    "secret-node-a-0123456789",
		Capabilities: []string{"voice"},
	}); err != nil {
		t.Fatalf("create node-a: %v", err)
	}
	if _, err := reg.Create(CreateRequest{
		ID:            "node-b",
		Name:          "Stream Node B",
		Region:        "us-east",
		WSURL:         "wss://b.example.com",
		PublicWHIPURL: "https://whip-b.example.com/whip",
		APIKey:        "key-node-b",
		APISecret:     "secret-node-b-0123456789",
		Capabilities:  []string{"stream"},
	}); err != nil {
		t.Fatalf("create node-b: %v", err)
	}

	// Duplicate API key rejected.
	if _, err := reg.Create(CreateRequest{
		ID:           "node-dup",
		Name:         "Dup",
		WSURL:        "wss://dup.example.com",
		APIKey:       "key-node-a",
		APISecret:    "secret-dup-0123456789",
		Capabilities: []string{"voice"},
	}); !errors.Is(err, ErrDuplicateAPIKey) {
		t.Fatalf("expected ErrDuplicateAPIKey, got %v", err)
	}

	// Resolution: voice-only node A falls back to default for stream when streamNodeID is empty.
	srt, err := reg.ResolveStreamNode("node-a", "")
	if err != nil || srt.Node.ID != DefaultNodeID {
		t.Fatalf("expected voice-only node stream fallback to default, got %+v err=%v", srt.Node.ID, err)
	}
	srt, err = reg.ResolveStreamNode("node-a", "node-b")
	if err != nil || srt.Node.ID != "node-b" {
		t.Fatalf("expected split stream node-b, got %+v err=%v", srt.Node.ID, err)
	}

	// Webhook iss-keyed verification.
	body := []byte(`{"event":"room_started","room":{"name":"mumbo-root"}}`)
	hdrA := signWebhookHeader(t, "key-node-a", "secret-node-a-0123456789", body)
	if nodeID, err := reg.VerifyWebhook(hdrA, body); err != nil || nodeID != "node-a" {
		t.Fatalf("expected webhook verified for node-a, got %q err=%v", nodeID, err)
	}
	hdrWrong := signWebhookHeader(t, "key-node-a", "wrong-secret", body)
	if _, err := reg.VerifyWebhook(hdrWrong, body); err == nil {
		t.Fatalf("expected wrong secret webhook to fail")
	}
	hdrUnknown := signWebhookHeader(t, "unknown-key", "secret-node-a-0123456789", body)
	if _, err := reg.VerifyWebhook(hdrUnknown, body); !errors.Is(err, ErrWebhookNodeNotFound) {
		t.Fatalf("expected ErrWebhookNodeNotFound, got %v", err)
	}

	// Disabled node rejects webhook.
	disabled := false
	if _, err := reg.Update("node-a", UpdateRequest{Enabled: &disabled}); err != nil {
		t.Fatalf("disable node-a: %v", err)
	}
	if _, err := reg.VerifyWebhook(hdrA, body); !errors.Is(err, ErrNodeDisabled) {
		t.Fatalf("expected ErrNodeDisabled, got %v", err)
	}

	// Re-enable and rotate secret.
	enabled := true
	newSecret := "rotated-secret-node-a-999"
	outcome, err := reg.Update("node-a", UpdateRequest{Enabled: &enabled, APISecret: &newSecret})
	if err != nil || !outcome.SecretRotated {
		t.Fatalf("expected secret rotation, got %+v err=%v", outcome, err)
	}
	if _, err := reg.VerifyWebhook(hdrA, body); err == nil {
		t.Fatalf("expected old secret to fail after rotation")
	}
	hdrRotated := signWebhookHeader(t, "key-node-a", newSecret, body)
	if nodeID, err := reg.VerifyWebhook(hdrRotated, body); err != nil || nodeID != "node-a" {
		t.Fatalf("expected rotated secret webhook to pass, got %q err=%v", nodeID, err)
	}

	// Probe healthy node and error node without leaking secret.
	probeA, err := reg.Probe(context.Background(), "node-a")
	if err != nil || probeA.Status != HealthHealthy || probeA.RoomCount != 1 {
		t.Fatalf("unexpected probeA: %+v err=%v", probeA, err)
	}
	if _, err := reg.Create(CreateRequest{
		ID:           "node-err",
		Name:         "Err Node",
		WSURL:        "wss://err.example.com",
		APIKey:       "key-node-err",
		APISecret:    "top-secret-leak-check",
		Capabilities: []string{"voice"},
	}); err != nil {
		t.Fatalf("create node-err: %v", err)
	}
	probeErr, err := reg.Probe(context.Background(), "node-err")
	if err != nil || probeErr.Status != HealthUnhealthy || strings.Contains(probeErr.ErrorMessage, "top-secret-leak-check") {
		t.Fatalf("unexpected probeErr: %+v err=%v", probeErr, err)
	}

	// Default node is protected.
	if err := reg.Delete(DefaultNodeID); !errors.Is(err, ErrDefaultNodeProtected) {
		t.Fatalf("expected ErrDefaultNodeProtected, got %v", err)
	}
}
