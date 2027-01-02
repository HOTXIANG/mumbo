package events

import "testing"

func TestPresenceStoreIgnoresMixerParticipant(t *testing.T) {
	p := NewPresenceStore()
	p.ApplyWebhook("participant_joined", "mumbo-room", "mumbo-mixer", "mixer")
	p.ApplyWebhook("participant_joined", "mumbo-room", "MUMBO-MIXER", "mixer")
	if p.ParticipantCount() != 0 {
		t.Fatalf("mixer tracked: %d", p.ParticipantCount())
	}
	p.ApplyWebhook("participant_joined", "mumbo-room", "alice", "Alice")
	p.ApplyWebhook("participant_left", "mumbo-room", "mumbo-mixer", "")
	if p.ParticipantCount() != 1 {
		t.Fatalf("participant count = %d", p.ParticipantCount())
	}
	for _, key := range []string{"mixer_shared_secret", "MUMBO_MIXER_SHARED_SECRET", "mixerSharedSecret"} {
		if !IsSensitiveKey(key) {
			t.Fatalf("IsSensitiveKey(%q) = false", key)
		}
	}
}
