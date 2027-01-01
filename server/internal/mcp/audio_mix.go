package mcp

// audioMixCapabilitiesSnapshot returns the safe read-only ADR-0009 capability
// object exposed by server_info. It never includes worker IDs, addresses,
// shared secrets, or raw tokens; unknown keys from the provider are dropped.
func audioMixCapabilitiesSnapshot(provider func() map[string]any) map[string]any {
	out := map[string]any{
		"server_audio_mix":            false,
		"default_downlink_audio_mode": "direct",
		"mixer_healthy_workers":       0,
	}
	if provider == nil {
		return out
	}
	caps := provider()
	if v, ok := caps["server_audio_mix"].(bool); ok {
		out["server_audio_mix"] = v
	}
	if v, ok := caps["default_downlink_audio_mode"].(string); ok && (v == "mixed" || v == "direct") {
		out["default_downlink_audio_mode"] = v
	}
	if v, ok := caps["mixer_healthy_workers"].(int); ok && v >= 0 {
		out["mixer_healthy_workers"] = v
	}
	return out
}
