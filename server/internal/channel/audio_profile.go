package channel

import (
	"fmt"
	"strings"
)

// AudioProfile identifies a channel-level audio quality and resilience preset.
// Defaults to AudioProfileVoice for backward compatibility.
type AudioProfile string

const (
	// AudioProfileVoice is the default speech-optimized wideband preset.
	AudioProfileVoice AudioProfile = "voice"
	// AudioProfileLowBandwidth minimizes bitrate for constrained or high-loss links.
	AudioProfileLowBandwidth AudioProfile = "low_bandwidth"
	// AudioProfileMusicHiFi enables stereo high-bitrate Opus with DTX disabled
	// (maps to client TF_NO_DTX) and recommends disabling speech NS/AGC for DAW safety.
	AudioProfileMusicHiFi AudioProfile = "music_hifi"

	// DefaultAudioSampleRateHz is the native Opus sample rate used across all presets.
	DefaultAudioSampleRateHz = 48000
	// MaxOpusBitrateBps is the RFC 6716 Opus maximum bitrate ceiling.
	MaxOpusBitrateBps = 510000
)

// AudioProfilePreset describes the recommended client capture/encoding defaults
// for a channel AudioProfile. All fields are OSS self-hosted compatible and never
// require LiveKit Cloud Krisp / BVC licenses.
type AudioProfilePreset struct {
	Profile               AudioProfile `json:"profile"`
	MaxBitrateBps         int          `json:"max_bitrate_bps"`
	Stereo                bool         `json:"stereo"`
	DTX                   bool         `json:"dtx"`
	RED                   bool         `json:"red"`
	InBandFEC             bool         `json:"in_band_fec"`
	SampleRateHz          int          `json:"sample_rate_hz"`
	RecommendedAEC        bool         `json:"recommended_aec"`
	RecommendedNS         bool         `json:"recommended_ns"`
	RecommendedAGC        bool         `json:"recommended_agc"`
	NoiseCancellationMode string       `json:"noise_cancellation_mode"`
}

// EffectiveAudioProfile returns AudioProfileVoice when p is empty.
func EffectiveAudioProfile(p AudioProfile) AudioProfile {
	if p == "" {
		return AudioProfileVoice
	}
	return p
}

// IsValid reports whether p is a supported AudioProfile enum value.
func (p AudioProfile) IsValid() bool {
	switch p {
	case AudioProfileVoice, AudioProfileLowBandwidth, AudioProfileMusicHiFi:
		return true
	default:
		return false
	}
}

// NormalizeAudioProfile trims raw and validates it against supported profiles.
// An empty value resolves to AudioProfileVoice.
func NormalizeAudioProfile(raw string) (AudioProfile, error) {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return AudioProfileVoice, nil
	}
	profile := AudioProfile(trimmed)
	if !profile.IsValid() {
		return "", fmt.Errorf("%w: unsupported audio_profile %q", ErrInvalidInput, raw)
	}
	return profile, nil
}

// Preset returns the recommended audio encoding and processing configuration
// for this profile, falling back to AudioProfileVoice if empty or unknown.
func (p AudioProfile) Preset() AudioProfilePreset {
	switch EffectiveAudioProfile(p) {
	case AudioProfileLowBandwidth:
		return AudioProfilePreset{
			Profile:               AudioProfileLowBandwidth,
			MaxBitrateBps:         12000,
			Stereo:                false,
			DTX:                   true,
			RED:                   true,
			InBandFEC:             true,
			SampleRateHz:          DefaultAudioSampleRateHz,
			RecommendedAEC:        true,
			RecommendedNS:         true,
			RecommendedAGC:        true,
			NoiseCancellationMode: "webrtc_ns",
		}
	case AudioProfileMusicHiFi:
		return AudioProfilePreset{
			Profile:               AudioProfileMusicHiFi,
			MaxBitrateBps:         256000,
			Stereo:                true,
			DTX:                   false,
			RED:                   true,
			InBandFEC:             true,
			SampleRateHz:          DefaultAudioSampleRateHz,
			RecommendedAEC:        false,
			RecommendedNS:         false,
			RecommendedAGC:        false,
			NoiseCancellationMode: "none",
		}
	default:
		return AudioProfilePreset{
			Profile:               AudioProfileVoice,
			MaxBitrateBps:         128000,
			Stereo:                false,
			DTX:                   true,
			RED:                   true,
			InBandFEC:             true,
			SampleRateHz:          DefaultAudioSampleRateHz,
			RecommendedAEC:        true,
			RecommendedNS:         true,
			RecommendedAGC:        true,
			NoiseCancellationMode: "webrtc_ns",
		}
	}
}
