package livekit

import (
	"errors"
	"fmt"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/livekit/protocol/auth"
)

const (
	// LoopbackRoomPrefix marks isolated ephemeral rooms used for private server
	// audio loopback monitoring. Rooms with this prefix must never appear in
	// public channels, presence, SSE presence_updated, active_users, or MCP summaries.
	LoopbackRoomPrefix = "mumbo-loopback-"
	// DefaultLoopbackTokenTTL is the default lifetime for ephemeral loopback token pairs.
	DefaultLoopbackTokenTTL = 5 * time.Minute
	// MinLoopbackTokenTTL is the minimum permitted TTL for loopback token pairs.
	MinLoopbackTokenTTL = 5 * time.Minute
	// MaxLoopbackTokenTTL is the maximum permitted TTL for loopback token pairs.
	MaxLoopbackTokenTTL = 10 * time.Minute

	maxLoopbackIdentityRunes = 128
)

var (
	// ErrInvalidLoopbackRoom indicates a loopback room name is missing the required
	// LoopbackRoomPrefix prefix or nonce suffix, or contains whitespace.
	ErrInvalidLoopbackRoom = errors.New("loopback room name must start with mumbo-loopback- and include a nonce")
	// ErrInvalidLoopbackTTL indicates a requested loopback token TTL falls outside [5m, 10m].
	ErrInvalidLoopbackTTL = errors.New("loopback token TTL must be between 5m and 10m")
)

// IsLoopbackRoom reports whether roomName designates an isolated private server
// loopback room.
func IsLoopbackRoom(roomName string) bool {
	return strings.HasPrefix(strings.TrimSpace(roomName), LoopbackRoomPrefix)
}

// LoopbackTokenPairRequest describes a request to mint a short-lived, dual-identity,
// hidden LiveKit JWT pair scoped to a single ephemeral loopback room.
type LoopbackTokenPairRequest struct {
	RoomName    string
	Identity    string
	DisplayName string
	TTL         time.Duration
}

// LoopbackTokenPairResult holds the minted publish-only and subscribe-only hidden
// LiveKit JWT pair for a private loopback session. Never log or expose raw tokens.
type LoopbackTokenPairResult struct {
	RoomName           string
	PublisherIdentity  string
	SubscriberIdentity string
	PublisherToken     string
	SubscriberToken    string
	IssuedAt           time.Time
	ExpiresAt          time.Time
	TTLSeconds         int64
}

// LoopbackTokenMinter mints dual-identity hidden LiveKit JWT pairs for private
// server loopback monitoring sessions.
type LoopbackTokenMinter interface {
	MintLoopbackTokenPair(req LoopbackTokenPairRequest) (LoopbackTokenPairResult, error)
}

var _ LoopbackTokenMinter = (*Minter)(nil)

// MintLoopbackTokenPair creates a publish-only hidden token and a subscribe-only
// hidden token with distinct identities scoped to a single mumbo-loopback-<nonce>
// room and bounded to a 5–10 minute TTL.
func (m *Minter) MintLoopbackTokenPair(req LoopbackTokenPairRequest) (LoopbackTokenPairResult, error) {
	roomName := strings.TrimSpace(req.RoomName)
	identity := strings.TrimSpace(req.Identity)
	if identity == "" || roomName == "" {
		return LoopbackTokenPairResult{}, ErrInvalidTokenRequest
	}
	if !IsLoopbackRoom(roomName) || strings.ContainsAny(roomName, " \t\r\n") {
		return LoopbackTokenPairResult{}, ErrInvalidLoopbackRoom
	}
	nonce := strings.TrimPrefix(roomName, LoopbackRoomPrefix)
	if nonce == "" {
		return LoopbackTokenPairResult{}, ErrInvalidLoopbackRoom
	}

	ttl := req.TTL
	if ttl <= 0 {
		ttl = DefaultLoopbackTokenTTL
	}
	if ttl < MinLoopbackTokenTTL || ttl > MaxLoopbackTokenTTL {
		return LoopbackTokenPairResult{}, ErrInvalidLoopbackTTL
	}

	displayName := strings.TrimSpace(req.DisplayName)
	if displayName == "" {
		displayName = identity
	}

	tag := nonce
	if len(tag) > 12 {
		tag = tag[:12]
	}
	pubIdentity := formatLoopbackIdentity(identity, "-loopback-pub-"+tag)
	subIdentity := formatLoopbackIdentity(identity, "-loopback-sub-"+tag)

	canPublishTrue := true
	canPublishFalse := false
	canSubscribeTrue := true
	canSubscribeFalse := false
	canPublishDataFalse := false

	pubGrant := &auth.VideoGrant{
		RoomJoin:          true,
		Room:              roomName,
		CanPublish:        &canPublishTrue,
		CanSubscribe:      &canSubscribeFalse,
		CanPublishData:    &canPublishDataFalse,
		CanPublishSources: PublishSourcesForChannel(false, false),
		Hidden:            true,
	}
	subGrant := &auth.VideoGrant{
		RoomJoin:       true,
		Room:           roomName,
		CanPublish:     &canPublishFalse,
		CanSubscribe:   &canSubscribeTrue,
		CanPublishData: &canPublishDataFalse,
		Hidden:         true,
	}

	pubToken, err := auth.NewAccessToken(m.apiKey, m.apiSecret).
		SetIdentity(pubIdentity).
		SetName(displayName).
		SetValidFor(ttl).
		SetVideoGrant(pubGrant).
		ToJWT()
	if err != nil {
		return LoopbackTokenPairResult{}, fmt.Errorf("sign loopback publisher token: %w", err)
	}

	subToken, err := auth.NewAccessToken(m.apiKey, m.apiSecret).
		SetIdentity(subIdentity).
		SetName(displayName).
		SetValidFor(ttl).
		SetVideoGrant(subGrant).
		ToJWT()
	if err != nil {
		return LoopbackTokenPairResult{}, fmt.Errorf("sign loopback subscriber token: %w", err)
	}

	issuedAt := m.now().UTC()
	ttlSeconds := int64(ttl / time.Second)
	return LoopbackTokenPairResult{
		RoomName:           roomName,
		PublisherIdentity:  pubIdentity,
		SubscriberIdentity: subIdentity,
		PublisherToken:     pubToken,
		SubscriberToken:    subToken,
		IssuedAt:           issuedAt,
		ExpiresAt:          issuedAt.Add(ttl),
		TTLSeconds:         ttlSeconds,
	}, nil
}

func formatLoopbackIdentity(base, suffix string) string {
	maxBaseRunes := maxLoopbackIdentityRunes - utf8.RuneCountInString(suffix)
	if maxBaseRunes <= 0 {
		return suffix
	}
	if utf8.RuneCountInString(base) <= maxBaseRunes {
		return base + suffix
	}
	runes := []rune(base)
	return string(runes[:maxBaseRunes]) + suffix
}
