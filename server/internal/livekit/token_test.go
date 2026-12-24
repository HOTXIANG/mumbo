package livekit

import (
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"strings"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"
)

func TestMintJoinToken(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	minter, err := NewMinter(apiKey, apiSecret, time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	res, err := minter.MintJoinToken(TokenRequest{
		Identity:    "alice",
		DisplayName: "Alice",
		RoomName:    "mumbo-root",
		Metadata:    `{"role":"host"}`,
	})
	if err != nil {
		t.Fatalf("MintJoinToken: %v", err)
	}

	if res.Token == "" {
		t.Fatal("expected non-empty token")
	}
	if res.RoomName != "mumbo-root" || res.Identity != "alice" || res.DisplayName != "Alice" {
		t.Fatalf("unexpected result metadata: %+v", res)
	}
	if res.TTLSeconds != 3600 {
		t.Fatalf("expected TTLSeconds 3600, got %d", res.TTLSeconds)
	}
	if res.IssuedAt.IsZero() {
		t.Fatal("expected non-zero IssuedAt")
	}
	if time.Until(res.ExpiresAt) <= 50*time.Minute {
		t.Fatalf("expected ExpiresAt ~1h in future, got %v", res.ExpiresAt)
	}

	verifier, err := auth.ParseAPIToken(res.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	if verifier.APIKey() != apiKey {
		t.Fatalf("expected api key %q, got %q", apiKey, verifier.APIKey())
	}

	_, claims, err := verifier.Verify(apiSecret)
	if err != nil {
		t.Fatalf("Verify: %v", err)
	}
	if claims.Identity != "alice" {
		t.Fatalf("expected identity alice, got %q", claims.Identity)
	}
	if claims.Name != "Alice" {
		t.Fatalf("expected name Alice, got %q", claims.Name)
	}
	if claims.Metadata != `{"role":"host"}` {
		t.Fatalf("unexpected metadata %q", claims.Metadata)
	}
	if claims.Video == nil || !claims.Video.RoomJoin || claims.Video.Room != "mumbo-root" {
		t.Fatalf("unexpected video grant: %+v", claims.Video)
	}
	if claims.Video.CanPublish == nil || !*claims.Video.CanPublish {
		t.Fatalf("expected CanPublish=true, got %+v", claims.Video.CanPublish)
	}
	if claims.Video.CanSubscribe == nil || !*claims.Video.CanSubscribe {
		t.Fatalf("expected CanSubscribe=true, got %+v", claims.Video.CanSubscribe)
	}
}

func TestMintJoinTokenBindsUserID(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)
	minter, err := NewMinter(apiKey, apiSecret, time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	res, err := minter.MintJoinToken(TokenRequest{
		UserID:      "usr_0123456789abcdef",
		Identity:    "spoofed-name",
		DisplayName: "Alice Renamed",
		RoomName:    "mumbo-root",
	})
	if err != nil {
		t.Fatalf("MintJoinToken: %v", err)
	}
	if res.Identity != "usr_0123456789abcdef" || res.DisplayName != "Alice Renamed" {
		t.Fatalf("expected bound user_id and mutable display_name, got %+v", res)
	}
	verifier, err := auth.ParseAPIToken(res.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	_, claims, err := verifier.Verify(apiSecret)
	if err != nil {
		t.Fatalf("Verify: %v", err)
	}
	if claims.Identity != "usr_0123456789abcdef" {
		t.Fatalf("expected JWT sub=usr_0123456789abcdef, got %q", claims.Identity)
	}
	if claims.Name != "Alice Renamed" {
		t.Fatalf("expected JWT name=Alice Renamed, got %q", claims.Name)
	}
}

func TestMintJoinTokenValidation(t *testing.T) {
	if _, err := NewMinter("", "secret", time.Hour); !errors.Is(err, ErrInvalidCredentials) {
		t.Fatalf("expected ErrInvalidCredentials, got %v", err)
	}
	minter, err := NewMinter("devkey", "super-secret-dev-key-at-least-32-bytes", time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	if _, err := minter.MintJoinToken(TokenRequest{RoomName: "mumbo-root"}); !errors.Is(err, ErrInvalidTokenRequest) {
		t.Fatalf("expected ErrInvalidTokenRequest for missing identity, got %v", err)
	}
	if _, err := minter.MintJoinToken(TokenRequest{Identity: "alice"}); !errors.Is(err, ErrInvalidTokenRequest) {
		t.Fatalf("expected ErrInvalidTokenRequest for missing room, got %v", err)
	}
}

func TestVerifyWebhook(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	minter, err := NewMinter(apiKey, apiSecret, time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	body := []byte(`{"event":"room_started","room":{"name":"mumbo-root"}}`)
	sum := sha256.Sum256(body)
	digest := base64.StdEncoding.EncodeToString(sum[:])

	at := auth.NewAccessToken(apiKey, apiSecret).
		SetValidFor(5 * time.Minute).
		SetSha256(digest)
	jwt, err := at.ToJWT()
	if err != nil {
		t.Fatalf("ToJWT: %v", err)
	}

	if err := minter.Verify(jwt, body); err != nil {
		t.Fatalf("Verify raw token: %v", err)
	}
	if err := minter.Verify("Bearer "+jwt, body); err != nil {
		t.Fatalf("Verify Bearer token: %v", err)
	}
	if err := minter.Verify("", body); !errors.Is(err, ErrInvalidWebhookAuth) {
		t.Fatalf("expected ErrInvalidWebhookAuth for empty header, got %v", err)
	}
	if err := minter.Verify(jwt, []byte(`{"event":"tampered"}`)); !errors.Is(err, ErrBodyHashMismatch) {
		t.Fatalf("expected ErrBodyHashMismatch, got %v", err)
	}

	wrongKey, err := NewMinter("otherkey", apiSecret, time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	if err := wrongKey.Verify(jwt, body); !errors.Is(err, ErrInvalidWebhookAuth) {
		t.Fatalf("expected ErrInvalidWebhookAuth for wrong api key, got %v", err)
	}
}

func TestMintJoinTokenIncludesNbfAndIatForRevocation(t *testing.T) {
	minter, err := NewMinter("devkey", "super-secret-dev-key-at-least-32-bytes", 2*time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	res, err := minter.MintJoinToken(TokenRequest{
		Identity: "bob",
		RoomName: "mumbo-root",
	})
	if err != nil {
		t.Fatalf("MintJoinToken: %v", err)
	}

	parts := strings.Split(res.Token, ".")
	if len(parts) != 3 {
		t.Fatalf("expected 3 JWT segments, got %d", len(parts))
	}
	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		t.Fatalf("decode JWT payload: %v", err)
	}
	var claims struct {
		Nbf int64 `json:"nbf"`
		Iat int64 `json:"iat"`
	}
	if err := json.Unmarshal(payloadBytes, &claims); err != nil {
		t.Fatalf("unmarshal JWT payload: %v", err)
	}
	if claims.Nbf <= 0 || claims.Iat <= 0 {
		t.Fatalf("expected positive nbf and iat claims for token revocation, got nbf=%d iat=%d", claims.Nbf, claims.Iat)
	}
}

func TestNormalizeRevokeTokenTs(t *testing.T) {
	now := time.Unix(1766590000, 500_000_000).UTC()

	ts, err := NormalizeRevokeTokenTs(time.Time{}, now)
	if err != nil || ts != 0 {
		t.Fatalf("zero time: want (0, nil), got (%d, %v)", ts, err)
	}

	for _, offset := range []time.Duration{-60 * time.Second, -15 * time.Second, 0, 30 * time.Second, 60 * time.Second} {
		target := now.Add(offset)
		got, err := NormalizeRevokeTokenTs(target, now)
		if err != nil {
			t.Fatalf("offset %v: unexpected error: %v", offset, err)
		}
		if got != target.Unix() {
			t.Fatalf("offset %v: want %d, got %d", offset, target.Unix(), got)
		}
	}

	for _, offset := range []time.Duration{-61 * time.Second, 61 * time.Second, -5 * time.Minute} {
		if _, err := NormalizeRevokeTokenTs(now.Add(offset), now); !errors.Is(err, ErrInvalidRevokeTokenTs) {
			t.Fatalf("offset %v: expected ErrInvalidRevokeTokenTs, got %v", offset, err)
		}
	}
}

func TestIsTokenRevoked(t *testing.T) {
	cutoff := time.Unix(1766590000, 0).UTC()

	if IsTokenRevoked(cutoff.Add(-time.Second), time.Time{}) {
		t.Fatal("zero cutoff must not revoke token")
	}
	if !IsTokenRevoked(time.Time{}, cutoff) {
		t.Fatal("zero token nbf must fail closed as revoked")
	}
	if !IsTokenRevoked(cutoff.Add(-time.Second), cutoff) {
		t.Fatal("token issued before cutoff must be revoked")
	}
	if IsTokenRevoked(cutoff, cutoff) {
		t.Fatal("token issued at exact cutoff must not be revoked")
	}
	if IsTokenRevoked(cutoff.Add(time.Second), cutoff) {
		t.Fatal("token issued after cutoff must not be revoked")
	}
}

func TestVerifyPreviousJoinToken(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	now := time.Now().UTC().Truncate(time.Second)
	minter, err := NewMinter(apiKey, apiSecret, 10*time.Minute)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	minter.now = func() time.Time { return now }

	res, err := minter.MintJoinToken(TokenRequest{
		Identity:    "alice",
		DisplayName: "Alice",
		RoomName:    "mumbo-root",
	})
	if err != nil {
		t.Fatalf("MintJoinToken: %v", err)
	}

	if err := minter.VerifyPreviousJoinToken(res.Token, "alice", "mumbo-root"); err != nil {
		t.Fatalf("expected valid previous token, got %v", err)
	}
	if err := minter.VerifyPreviousJoinToken("Bearer "+res.Token, "alice", "mumbo-root"); err != nil {
		t.Fatalf("expected Bearer-prefixed previous token to pass, got %v", err)
	}

	// Expired within grace window (e.g. 2 hours after expiry) should still be accepted.
	minter.now = func() time.Time { return now.Add(2 * time.Hour) }
	if err := minter.VerifyPreviousJoinToken(res.Token, "alice", "mumbo-root"); err != nil {
		t.Fatalf("expected expired token within grace window to pass, got %v", err)
	}

	// Expired beyond grace window must fail.
	minter.now = func() time.Time { return now.Add(DefaultPreviousTokenGraceWindow + time.Hour) }
	if err := minter.VerifyPreviousJoinToken(res.Token, "alice", "mumbo-root"); !errors.Is(err, ErrInvalidPreviousToken) {
		t.Fatalf("expected ErrInvalidPreviousToken beyond grace window, got %v", err)
	}

	minter.now = func() time.Time { return now }
	// Identity mismatch, room mismatch, wrong secret, wrong key, malformed.
	cases := []struct {
		name  string
		token string
		id    string
		room  string
	}{
		{"wrong_identity", res.Token, "bob", "mumbo-root"},
		{"wrong_room", res.Token, "alice", "mumbo-other"},
		{"tampered_sig", res.Token + "x", "alice", "mumbo-root"},
		{"malformed", "not-a-jwt", "alice", "mumbo-root"},
		{"empty", "", "alice", "mumbo-root"},
	}
	for _, tc := range cases {
		err := minter.VerifyPreviousJoinToken(tc.token, tc.id, tc.room)
		if !errors.Is(err, ErrInvalidPreviousToken) {
			t.Fatalf("%s: expected ErrInvalidPreviousToken, got %v", tc.name, err)
		}
		if tc.token != "" && strings.Contains(err.Error(), tc.token) {
			t.Fatalf("%s: error leaked raw token", tc.name)
		}
	}

	wrongSecret, _ := NewMinter(apiKey, "different-secret-at-least-32-bytes-long", 10*time.Minute)
	if err := wrongSecret.VerifyPreviousJoinToken(res.Token, "alice", "mumbo-root"); !errors.Is(err, ErrInvalidPreviousToken) {
		t.Fatalf("wrong secret: expected ErrInvalidPreviousToken, got %v", err)
	}
	wrongKey, _ := NewMinter("otherkey", apiSecret, 10*time.Minute)
	if err := wrongKey.VerifyPreviousJoinToken(res.Token, "alice", "mumbo-root"); !errors.Is(err, ErrInvalidPreviousToken) {
		t.Fatalf("wrong key: expected ErrInvalidPreviousToken, got %v", err)
	}
}

func TestVerifyActiveJoinToken(t *testing.T) {
	now := time.Now().UTC()
	minter, err := NewMinter("devkey", "super-secret-signing-key-32bytes", 10*time.Minute)
	if err != nil {
		t.Fatal(err)
	}
	minter.now = func() time.Time { return now }

	res, err := minter.MintJoinToken(TokenRequest{Identity: "alice", RoomName: "mumbo-root"})
	if err != nil {
		t.Fatal(err)
	}
	id, room, err := minter.VerifyActiveJoinToken("Bearer " + res.Token)
	if err != nil || id != "alice" || room != "mumbo-root" {
		t.Fatalf("expected valid active token, got id=%q room=%q err=%v", id, room, err)
	}

	// Strictly rejects expired token (no grace window for active auth).
	now = now.Add(11 * time.Minute)
	if _, _, err := minter.VerifyActiveJoinToken(res.Token); !errors.Is(err, ErrInvalidPreviousToken) {
		t.Fatalf("expected ErrInvalidPreviousToken for expired token, got %v", err)
	}
}
