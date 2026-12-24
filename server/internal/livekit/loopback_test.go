package livekit

import (
	"errors"
	"strings"
	"testing"
	"time"
	"unicode/utf8"

	"github.com/livekit/protocol/auth"
)

func TestMintLoopbackTokenPair(t *testing.T) {
	m, err := NewMinter("devkey", "test-loopback-secret-value", 2*time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	res, err := m.MintLoopbackTokenPair(LoopbackTokenPairRequest{
		RoomName:    LoopbackRoomPrefix + "abcdef0123456789",
		Identity:    "alice",
		DisplayName: "Alice",
	})
	if err != nil {
		t.Fatalf("MintLoopbackTokenPair: %v", err)
	}
	if res.TTLSeconds != int64(DefaultLoopbackTokenTTL/time.Second) {
		t.Fatalf("expected TTLSeconds=300, got %d", res.TTLSeconds)
	}
	if res.PublisherIdentity == res.SubscriberIdentity {
		t.Fatalf("publisher and subscriber identities must differ: %q", res.PublisherIdentity)
	}
	if res.PublisherToken == res.SubscriberToken {
		t.Fatal("publisher and subscriber tokens must differ")
	}

	// Verify publisher claims.
	pubV, err := auth.ParseAPIToken(res.PublisherToken)
	if err != nil {
		t.Fatalf("ParseAPIToken(pub): %v", err)
	}
	_, pubClaims, err := pubV.Verify("test-loopback-secret-value")
	if err != nil {
		t.Fatalf("Verify(pub): %v", err)
	}
	if pubClaims.Video == nil || !pubClaims.Video.RoomJoin || pubClaims.Video.Room != res.RoomName {
		t.Fatalf("unexpected pub room grant: %+v", pubClaims.Video)
	}
	if pubClaims.Video.CanPublish == nil || !*pubClaims.Video.CanPublish {
		t.Fatalf("expected pub CanPublish=true, got %+v", pubClaims.Video.CanPublish)
	}
	if pubClaims.Video.CanSubscribe == nil || *pubClaims.Video.CanSubscribe {
		t.Fatalf("expected pub CanSubscribe=false, got %+v", pubClaims.Video.CanSubscribe)
	}
	if pubClaims.Video.CanPublishData == nil || *pubClaims.Video.CanPublishData {
		t.Fatalf("expected pub CanPublishData=false, got %+v", pubClaims.Video.CanPublishData)
	}
	if !pubClaims.Video.Hidden {
		t.Fatal("expected pub Hidden=true")
	}

	// Verify subscriber claims.
	subV, err := auth.ParseAPIToken(res.SubscriberToken)
	if err != nil {
		t.Fatalf("ParseAPIToken(sub): %v", err)
	}
	_, subClaims, err := subV.Verify("test-loopback-secret-value")
	if err != nil {
		t.Fatalf("Verify(sub): %v", err)
	}
	if subClaims.Video == nil || !subClaims.Video.RoomJoin || subClaims.Video.Room != res.RoomName {
		t.Fatalf("unexpected sub room grant: %+v", subClaims.Video)
	}
	if subClaims.Video.CanPublish == nil || *subClaims.Video.CanPublish {
		t.Fatalf("expected sub CanPublish=false, got %+v", subClaims.Video.CanPublish)
	}
	if subClaims.Video.CanSubscribe == nil || !*subClaims.Video.CanSubscribe {
		t.Fatalf("expected sub CanSubscribe=true, got %+v", subClaims.Video.CanSubscribe)
	}
	if subClaims.Video.CanPublishData == nil || *subClaims.Video.CanPublishData {
		t.Fatalf("expected sub CanPublishData=false, got %+v", subClaims.Video.CanPublishData)
	}
	if !subClaims.Video.Hidden {
		t.Fatal("expected sub Hidden=true")
	}
}

func TestMintLoopbackTokenPairValidation(t *testing.T) {
	m, err := NewMinter("devkey", "secret", time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	if _, err := m.MintLoopbackTokenPair(LoopbackTokenPairRequest{RoomName: "mumbo-root", Identity: "alice"}); !errors.Is(err, ErrInvalidLoopbackRoom) {
		t.Fatalf("expected ErrInvalidLoopbackRoom for non-loopback room, got %v", err)
	}
	if _, err := m.MintLoopbackTokenPair(LoopbackTokenPairRequest{RoomName: LoopbackRoomPrefix, Identity: "alice"}); !errors.Is(err, ErrInvalidLoopbackRoom) {
		t.Fatalf("expected ErrInvalidLoopbackRoom for empty nonce, got %v", err)
	}
	if _, err := m.MintLoopbackTokenPair(LoopbackTokenPairRequest{RoomName: LoopbackRoomPrefix + "abc", Identity: "alice", TTL: 4 * time.Minute}); !errors.Is(err, ErrInvalidLoopbackTTL) {
		t.Fatalf("expected ErrInvalidLoopbackTTL for TTL<5m, got %v", err)
	}
	if _, err := m.MintLoopbackTokenPair(LoopbackTokenPairRequest{RoomName: LoopbackRoomPrefix + "abc", Identity: "alice", TTL: 11 * time.Minute}); !errors.Is(err, ErrInvalidLoopbackTTL) {
		t.Fatalf("expected ErrInvalidLoopbackTTL for TTL>10m, got %v", err)
	}

	// Long identity must be safely bounded.
	longID := strings.Repeat("a", 128)
	res, err := m.MintLoopbackTokenPair(LoopbackTokenPairRequest{
		RoomName: LoopbackRoomPrefix + "1234567890abcdef",
		Identity: longID,
		TTL:      MaxLoopbackTokenTTL,
	})
	if err != nil {
		t.Fatalf("MintLoopbackTokenPair long id: %v", err)
	}
	if utf8.RuneCountInString(res.PublisherIdentity) > maxLoopbackIdentityRunes || utf8.RuneCountInString(res.SubscriberIdentity) > maxLoopbackIdentityRunes {
		t.Fatalf("expected bounded identities <= %d runes, got pub=%d sub=%d",
			maxLoopbackIdentityRunes,
			utf8.RuneCountInString(res.PublisherIdentity),
			utf8.RuneCountInString(res.SubscriberIdentity),
		)
	}
	if res.TTLSeconds != 600 {
		t.Fatalf("expected TTLSeconds=600, got %d", res.TTLSeconds)
	}
}
