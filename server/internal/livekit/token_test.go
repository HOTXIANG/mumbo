package livekit

import (
	"crypto/sha256"
	"encoding/base64"
	"errors"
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
