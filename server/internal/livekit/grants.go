package livekit

import (
	"errors"
	"fmt"
	"maps"
	"slices"
	"strings"

	lkproto "github.com/livekit/protocol/livekit"
)

const (
	// ReservedAttributePrefix is reserved by LiveKit for system-managed participant attributes.
	ReservedAttributePrefix = "lk."
	// MaxMetadataBytes is the maximum UTF-8 byte length allowed for participant and room metadata.
	MaxMetadataBytes = 2048
	// MaxAttributesBytes is the maximum cumulative UTF-8 byte length (keys + values) for participant attributes.
	MaxAttributesBytes = 2048
	// MaxAttributeKeyBytes is the maximum UTF-8 byte length allowed for a single attribute key.
	MaxAttributeKeyBytes = 128
	// MaxAttributeCount is the maximum number of participant attribute entries allowed in one request.
	MaxAttributeCount = 64
)

var (
	// ErrInvalidMetadata indicates metadata exceeds the configured byte limit.
	ErrInvalidMetadata = errors.New("metadata exceeds maximum size of 2048 bytes")
	// ErrInvalidAttributes indicates participant attributes violate namespace or size constraints.
	ErrInvalidAttributes = errors.New("invalid participant attributes")
	// ErrInvalidPublishSource indicates an unrecognized or disallowed TrackSource name.
	ErrInvalidPublishSource = errors.New("invalid publish source")
	// ErrInvalidSubscriptionRequest indicates missing or invalid UpdateSubscriptions parameters.
	ErrInvalidSubscriptionRequest = errors.New("invalid subscription update request")
	// ErrRoomNotFound indicates the target LiveKit room was not found.
	ErrRoomNotFound = errors.New("livekit room not found")
)

var validPublishSources = map[string]lkproto.TrackSource{
	"camera":             lkproto.TrackSource_CAMERA,
	"microphone":         lkproto.TrackSource_MICROPHONE,
	"screen_share":       lkproto.TrackSource_SCREEN_SHARE,
	"screen_share_audio": lkproto.TrackSource_SCREEN_SHARE_AUDIO,
}

// ValidateMetadata enforces the strict UTF-8 byte limit aligned with LiveKit v1.14.1.
func ValidateMetadata(metadata string) error {
	if len(metadata) > MaxMetadataBytes {
		return fmt.Errorf("%w: got %d bytes", ErrInvalidMetadata, len(metadata))
	}
	return nil
}

// ValidateAttributes validates participant attributes against LiveKit's reserved lk.
// namespace prefix, key validity, entry count, and cumulative 2KiB byte cap.
// It returns a cloned map when non-empty so callers cannot mutate minted claims.
func ValidateAttributes(attrs map[string]string) (map[string]string, error) {
	if len(attrs) == 0 {
		return nil, nil
	}
	if len(attrs) > MaxAttributeCount {
		return nil, fmt.Errorf("%w: too many entries (%d > %d)", ErrInvalidAttributes, len(attrs), MaxAttributeCount)
	}

	keys := slices.Sorted(maps.Keys(attrs))
	totalBytes := 0
	for _, k := range keys {
		if strings.TrimSpace(k) == "" {
			return nil, fmt.Errorf("%w: key must not be empty", ErrInvalidAttributes)
		}
		if k != strings.TrimSpace(k) {
			return nil, fmt.Errorf("%w: key %q must not have leading or trailing whitespace", ErrInvalidAttributes, k)
		}
		if strings.HasPrefix(strings.ToLower(k), ReservedAttributePrefix) {
			return nil, fmt.Errorf("%w: key %q uses reserved prefix %q", ErrInvalidAttributes, k, ReservedAttributePrefix)
		}
		if len(k) > MaxAttributeKeyBytes {
			return nil, fmt.Errorf("%w: key %q exceeds %d bytes", ErrInvalidAttributes, k, MaxAttributeKeyBytes)
		}
		v := attrs[k]
		totalBytes += len(k) + len(v)
		if totalBytes > MaxAttributesBytes {
			return nil, fmt.Errorf("%w: total size exceeds %d bytes", ErrInvalidAttributes, MaxAttributesBytes)
		}
	}

	return maps.Clone(attrs), nil
}

// IsValidPublishSource reports whether s names a supported LiveKit TrackSource
// (camera, microphone, screen_share, screen_share_audio).
func IsValidPublishSource(s string) bool {
	_, ok := validPublishSources[strings.ToLower(strings.TrimSpace(s))]
	return ok
}

// PublishSourcesForChannel returns the SFU-enforced VideoGrant.canPublishSources
// slice derived from a channel's media ACL flags. By default (audio-only), only
// "microphone" is permitted; "screen_share" and "screen_share_audio" require
// allowScreenShare, and "camera" requires allowVideo.
func PublishSourcesForChannel(allowScreenShare, allowVideo bool) []string {
	return PublishSourcesForPermissions(true, allowScreenShare, allowScreenShare, allowVideo)
}

// PublishSourcesForPermissions maps effective per-source ACL flags to LiveKit
// VideoGrant.canPublishSources strings in deterministic order.
func PublishSourcesForPermissions(speak, screenShare, screenShareAudio, camera bool) []string {
	sources := make([]string, 0, 4)
	if speak {
		sources = append(sources, "microphone")
	}
	if screenShare {
		sources = append(sources, "screen_share")
	}
	if screenShareAudio {
		sources = append(sources, "screen_share_audio")
	}
	if camera {
		sources = append(sources, "camera")
	}
	return sources
}

// NormalizePublishSources validates, lowercases, and deduplicates publish sources
// while preserving first-seen order. An empty slice returns nil, nil.
func NormalizePublishSources(sources []string) ([]string, error) {
	if len(sources) == 0 {
		return nil, nil
	}

	seen := make(map[string]struct{}, len(sources))
	out := make([]string, 0, len(sources))
	for _, raw := range sources {
		norm := strings.ToLower(strings.TrimSpace(raw))
		if _, ok := validPublishSources[norm]; !ok {
			return nil, fmt.Errorf("%w: %q", ErrInvalidPublishSource, raw)
		}
		if _, dup := seen[norm]; dup {
			continue
		}
		seen[norm] = struct{}{}
		out = append(out, norm)
	}
	return out, nil
}
