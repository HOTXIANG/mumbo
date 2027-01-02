package livekit

import (
	"testing"
	"time"
)

func TestIsMixerIdentity(t *testing.T) {
	for _, id := range []string{"mumbo-mixer", "MUMBO-MIXER", "  Mumbo-Mixer\t"} {
		if !IsMixerIdentity(id) {
			t.Fatalf("IsMixerIdentity(%q) = false", id)
		}
	}
	for _, id := range []string{"", "mumbo-mixer-2", "mixer", "alice", "mumbo mixer"} {
		if IsMixerIdentity(id) {
			t.Fatalf("IsMixerIdentity(%q) = true", id)
		}
	}
	if MixTrackName(" alice ") != "mumbo-mix:alice" {
		t.Fatalf("MixTrackName = %q", MixTrackName(" alice "))
	}
}

func TestMintJoinTokenTTLOverride(t *testing.T) {
	m, err := NewMinter("devkey", "super-secret-dev-key-at-least-32-bytes", time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	res, err := m.MintJoinToken(TokenRequest{Identity: MixerIdentity, RoomName: "mumbo-room", Hidden: true, TTL: 10 * time.Minute})
	if err != nil {
		t.Fatalf("MintJoinToken: %v", err)
	}
	if res.TTLSeconds != 600 || res.ExpiresAt.Sub(res.IssuedAt) != 10*time.Minute {
		t.Fatalf("ttl override ignored: %+v", res)
	}
	res, err = m.MintJoinToken(TokenRequest{Identity: "alice", RoomName: "mumbo-room"})
	if err != nil || res.TTLSeconds != 3600 {
		t.Fatalf("default ttl = %+v err=%v", res, err)
	}
}
