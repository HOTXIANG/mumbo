package livekit

import "strings"

const (
	// MixerIdentity is the reserved LiveKit participant identity used by the
	// hidden server-side audio mixer worker (ADR-0009). Public token endpoints
	// must never mint tokens for it, and presence, capacity, read-receipt, and
	// SSE join/leave paths must ignore it.
	MixerIdentity = "mumbo-mixer"
	// MixTrackPrefix prefixes the per-listener mix-minus downlink track name
	// published by the mixer worker (`mumbo-mix:<listener_identity>`).
	MixTrackPrefix = "mumbo-mix:"
	// MixerSampleRateHz is the fixed mixer output sample rate.
	MixerSampleRateHz = 48000
	// MixerChannels is the fixed mixer output channel count (stereo).
	MixerChannels = 2
)

// IsMixerIdentity reports whether identity designates the reserved hidden
// server-side mixer participant (case-insensitive, surrounding whitespace ignored).
func IsMixerIdentity(identity string) bool {
	return strings.EqualFold(strings.TrimSpace(identity), MixerIdentity)
}

// MixTrackName returns the per-listener mixed downlink track name for listenerIdentity.
func MixTrackName(listenerIdentity string) string {
	return MixTrackPrefix + strings.TrimSpace(listenerIdentity)
}
