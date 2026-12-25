package channel

import (
	"errors"
	"os"
	"path/filepath"
	"testing"
)

func TestAudioProfilePresets(t *testing.T) {
	voice := AudioProfileVoice.Preset()
	if voice.Profile != AudioProfileVoice || voice.MaxBitrateBps != 128000 || voice.SampleRateHz != 48000 || voice.Stereo || !voice.DTX || !voice.RED || !voice.InBandFEC {
		t.Fatalf("unexpected voice preset: %+v", voice)
	}
	if !voice.RecommendedAEC || !voice.RecommendedNS || !voice.RecommendedAGC || voice.NoiseCancellationMode != "webrtc_ns" {
		t.Fatalf("unexpected voice processing recommendations: %+v", voice)
	}

	low := AudioProfileLowBandwidth.Preset()
	if low.Profile != AudioProfileLowBandwidth || low.MaxBitrateBps != 12000 || low.MaxBitrateBps >= voice.MaxBitrateBps || low.Stereo || !low.DTX || !low.RED {
		t.Fatalf("unexpected low_bandwidth preset: %+v", low)
	}

	music := AudioProfileMusicHiFi.Preset()
	if music.Profile != AudioProfileMusicHiFi || music.MaxBitrateBps != 256000 || music.SampleRateHz != 48000 || !music.Stereo || music.DTX || !music.RED || !music.InBandFEC {
		t.Fatalf("unexpected music_hifi preset: %+v", music)
	}
	if MaxOpusBitrateBps != 510000 || music.MaxBitrateBps <= voice.MaxBitrateBps || music.MaxBitrateBps > MaxOpusBitrateBps {
		t.Fatalf("music_hifi bitrate out of expected range: %d (ceiling %d)", music.MaxBitrateBps, MaxOpusBitrateBps)
	}
	if music.RecommendedAEC || music.RecommendedNS || music.RecommendedAGC || music.NoiseCancellationMode != "none" {
		t.Fatalf("music_hifi must recommend voice processing off for DAW safety: %+v", music)
	}

	if got := AudioProfile("").Preset(); got.Profile != AudioProfileVoice {
		t.Fatalf("empty profile preset fallback got %q, want %q", got.Profile, AudioProfileVoice)
	}
}

func TestAudioProfileStoreAndUpdate(t *testing.T) {
	store := NewStore()

	root, err := store.Get(RootChannelID)
	if err != nil {
		t.Fatalf("get root: %v", err)
	}
	if root.AudioProfile != AudioProfileVoice {
		t.Fatalf("root audio_profile = %q, want %q", root.AudioProfile, AudioProfileVoice)
	}

	musicCh, err := store.Create(CreateRequest{
		Name:         "Studio",
		AudioProfile: "music_hifi",
	})
	if err != nil {
		t.Fatalf("create music_hifi channel: %v", err)
	}
	if musicCh.AudioProfile != AudioProfileMusicHiFi {
		t.Fatalf("created audio_profile = %q, want %q", musicCh.AudioProfile, AudioProfileMusicHiFi)
	}

	if _, err := store.Create(CreateRequest{
		Name:         "Bad",
		AudioProfile: "krisp_ultra",
	}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("invalid audio_profile err = %v, want ErrInvalidInput", err)
	}

	empty := "  "
	if _, err := store.Update(musicCh.ID, UpdateRequest{AudioProfile: &empty}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("empty update audio_profile err = %v, want ErrInvalidInput", err)
	}

	low := "low_bandwidth"
	updated, err := store.Update(musicCh.ID, UpdateRequest{AudioProfile: &low})
	if err != nil {
		t.Fatalf("update audio_profile: %v", err)
	}
	if updated.AudioProfile != AudioProfileLowBandwidth {
		t.Fatalf("updated audio_profile = %q, want %q", updated.AudioProfile, AudioProfileLowBandwidth)
	}
}

func TestAudioProfilePersistenceBackwardCompat(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "channels.json")

	legacyJSON := `[
  {
    "id": "root",
    "parent_id": null,
    "name": "Root",
    "description": "Legacy root",
    "position": 0,
    "max_users": 0,
    "room_name": "mumbo-root",
    "created_at": "2026-12-24T12:00:00Z"
  }
]`
	if err := os.WriteFile(path, []byte(legacyJSON), 0o600); err != nil {
		t.Fatalf("write legacy channels.json: %v", err)
	}

	p, err := NewJSONFilePersistence(path)
	if err != nil {
		t.Fatalf("new persistence: %v", err)
	}
	store, err := NewPersistentStore(p)
	if err != nil {
		t.Fatalf("load legacy store: %v", err)
	}

	root, err := store.Get(RootChannelID)
	if err != nil {
		t.Fatalf("get root: %v", err)
	}
	if root.AudioProfile != AudioProfileVoice {
		t.Fatalf("legacy root audio_profile = %q, want %q", root.AudioProfile, AudioProfileVoice)
	}

	ch, err := store.Create(CreateRequest{
		Name:         "Rehearsal",
		AudioProfile: "music_hifi",
	})
	if err != nil {
		t.Fatalf("create music_hifi channel: %v", err)
	}

	reloaded, err := NewPersistentStore(p)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	got, err := reloaded.Get(ch.ID)
	if err != nil {
		t.Fatalf("get reloaded channel: %v", err)
	}
	if got.AudioProfile != AudioProfileMusicHiFi {
		t.Fatalf("reloaded audio_profile = %q, want %q", got.AudioProfile, AudioProfileMusicHiFi)
	}
}
