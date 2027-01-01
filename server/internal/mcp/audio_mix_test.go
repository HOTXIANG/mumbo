package mcp

import (
	"encoding/json"
	"strings"
	"testing"
)

func TestAudioMixCapabilitiesSnapshotIsSafe(t *testing.T) {
	def := audioMixCapabilitiesSnapshot(nil)
	if def["server_audio_mix"] != false || def["default_downlink_audio_mode"] != "direct" || def["mixer_healthy_workers"] != 0 {
		t.Fatalf("defaults = %+v", def)
	}
	got := audioMixCapabilitiesSnapshot(func() map[string]any {
		return map[string]any{
			"server_audio_mix":            true,
			"default_downlink_audio_mode": "mixed",
			"mixer_healthy_workers":       2,
			"worker_addresses":            []string{"10.0.0.5:9000"},
			"mixer_shared_secret":         "should-never-appear",
		}
	})
	raw, _ := json.Marshal(got)
	if strings.Contains(string(raw), "10.0.0.5") || strings.Contains(string(raw), "should-never-appear") || len(got) != 3 {
		t.Fatalf("snapshot leaked unsafe keys: %s", raw)
	}
	if got["server_audio_mix"] != true || got["default_downlink_audio_mode"] != "mixed" || got["mixer_healthy_workers"] != 2 {
		t.Fatalf("snapshot = %+v", got)
	}
	bad := audioMixCapabilitiesSnapshot(func() map[string]any {
		return map[string]any{"default_downlink_audio_mode": "stereo", "mixer_healthy_workers": -1}
	})
	if bad["default_downlink_audio_mode"] != "direct" || bad["mixer_healthy_workers"] != 0 {
		t.Fatalf("invalid values must be dropped: %+v", bad)
	}
}
