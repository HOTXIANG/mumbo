package livekit

import (
	"context"
	"crypto/hmac"
	"crypto/sha256"
	"crypto/subtle"
	"encoding/base64"
	"encoding/json"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/livekit/protocol/auth"
)

var (
	// ErrInvalidCredentials indicates empty API key or secret.
	ErrInvalidCredentials = errors.New("livekit API key and secret are required")
	// ErrInvalidTokenRequest indicates missing identity or room name.
	ErrInvalidTokenRequest = errors.New("identity and room name are required")
	// ErrInvalidWebhookAuth indicates a missing or invalid webhook Authorization JWT.
	ErrInvalidWebhookAuth = errors.New("invalid webhook authorization token")
	// ErrBodyHashMismatch indicates the webhook payload digest does not match the JWT claim.
	ErrBodyHashMismatch = errors.New("webhook body hash mismatch")
	// ErrInvalidRevocationRequest indicates a missing room name or participant identity.
	ErrInvalidRevocationRequest = errors.New("room name and identity are required")
	// ErrInvalidRevokeTokenTs indicates revoke_token_ts falls outside LiveKit's ±60s window.
	ErrInvalidRevokeTokenTs = errors.New("revoke_token_ts must be within 60 seconds of current time")
	// ErrInvalidPreviousToken indicates a supplied previous_token failed signature, binding, or grace-window checks.
	ErrInvalidPreviousToken = errors.New("invalid previous join token")
)

// DefaultPreviousTokenGraceWindow is the maximum duration after JWT expiry during
// which a validly signed previous_token is still accepted on /token/refresh.
const DefaultPreviousTokenGraceWindow = 24 * time.Hour

const previousTokenClockSkew = 60 * time.Second

// MaxRevokeTokenSkew is the maximum offset accepted by LiveKit v1.14.1 for
// RoomParticipantIdentity.revoke_token_ts relative to the SFU server clock.
const MaxRevokeTokenSkew = 60 * time.Second

// TokenRevocationRequest describes a participant token revocation request
// mapped to LiveKit's RoomService.RemoveParticipant RPC (revoke_token_ts).
type TokenRevocationRequest struct {
	RoomName     string
	Identity     string
	RevokeBefore time.Time
}

// TokenRevoker revokes existing join tokens for a participant in a room.
// Implementations must never log or return API secrets or raw JWTs.
type TokenRevoker interface {
	RevokeParticipantTokens(ctx context.Context, req TokenRevocationRequest) error
}

// NormalizeRevokeTokenTs converts an optional revocation cutoff timestamp into
// LiveKit's Unix-second revoke_token_ts claim. A zero time returns 0, deferring
// cutoff selection to LiveKit (server now with a 1-minute leeway). Non-zero
// values must fall within ±MaxRevokeTokenSkew of now.
func NormalizeRevokeTokenTs(revokeBefore, now time.Time) (int64, error) {
	if revokeBefore.IsZero() {
		return 0, nil
	}
	if now.IsZero() {
		now = time.Now()
	}
	ts := revokeBefore.UTC().Unix()
	nowSec := now.UTC().Unix()
	skew := int64(MaxRevokeTokenSkew / time.Second)
	if ts < nowSec-skew || ts > nowSec+skew {
		return 0, ErrInvalidRevokeTokenTs
	}
	return ts, nil
}

// IsTokenRevoked reports whether a token with the given nbf (or iat fallback)
// timestamp is invalidated by an explicit revoke_token_ts cutoff, matching
// LiveKit v1.14.1's zero-leeway Unix-second comparison.
func IsTokenRevoked(tokenNotBefore, revokeBefore time.Time) bool {
	if revokeBefore.IsZero() {
		return false
	}
	if tokenNotBefore.IsZero() {
		return true
	}
	return revokeBefore.UTC().Unix() > tokenNotBefore.UTC().Unix()
}

// TokenRequest describes a LiveKit room join token request.
// When UserID is set, the minted LiveKit JWT identity (sub) is strictly bound
// to UserID, decoupling stable user identity from mutable display names.
// Zero values preserve the legacy default policy (CanPublish, CanSubscribe,
// and CanPublishData granted; privileged flags false).
type TokenRequest struct {
	UserID               string
	Identity             string
	DisplayName          string
	RoomName             string
	Metadata             string
	Attributes           map[string]string
	CanPublish           *bool
	CanSubscribe         *bool
	CanPublishData       *bool
	CanPublishSources    []string
	CanUpdateOwnMetadata *bool
	CanSubscribeMetrics  *bool
	Hidden               bool
	Agent                bool
	Recorder             bool
	// TTL optionally overrides the minter's default token validity when positive.
	TTL time.Duration
}

// TokenResult holds the minted LiveKit JWT and associated metadata.
type TokenResult struct {
	Token       string
	Identity    string
	DisplayName string
	RoomName    string
	ExpiresAt   time.Time
	IssuedAt    time.Time
	TTLSeconds  int64
}

// PreviousTokenVerifier optionally validates a previously issued join token
// supplied during POST /api/v1/channels/{id}/token/refresh. Implementations
// must never include raw JWTs in returned errors.
type PreviousTokenVerifier interface {
	VerifyPreviousJoinToken(rawToken, expectedIdentity, expectedRoom string) error
}

// IdentityTokenVerifier verifies a strictly unexpired LiveKit join JWT signed
// by this server and returns the authenticated participant identity and room.
// Implementations must never include raw JWTs in returned errors.
type IdentityTokenVerifier interface {
	VerifyActiveJoinToken(rawToken string) (identity string, roomName string, err error)
}

// TokenMinter mints LiveKit room join tokens.
type TokenMinter interface {
	MintJoinToken(req TokenRequest) (TokenResult, error)
}

// WebhookVerifier validates inbound LiveKit webhook signatures.
type WebhookVerifier interface {
	Verify(authHeader string, body []byte) error
}

// Minter mints and verifies LiveKit JWTs using a static API key/secret pair.
type Minter struct {
	apiKey    string
	apiSecret string
	ttl       time.Duration
	now       func() time.Time
}

// NewMinter constructs a Minter with the provided LiveKit credentials and token TTL.
func NewMinter(apiKey, apiSecret string, ttl time.Duration) (*Minter, error) {
	apiKey = strings.TrimSpace(apiKey)
	apiSecret = strings.TrimSpace(apiSecret)
	if apiKey == "" || apiSecret == "" {
		return nil, ErrInvalidCredentials
	}
	if ttl <= 0 {
		ttl = 2 * time.Hour
	}
	return &Minter{
		apiKey:    apiKey,
		apiSecret: apiSecret,
		ttl:       ttl,
		now:       time.Now,
	}, nil
}

// MintJoinToken creates a signed LiveKit AccessToken JWT granting join/publish/subscribe
// access to the requested room.
func (m *Minter) MintJoinToken(req TokenRequest) (TokenResult, error) {
	identity := strings.TrimSpace(req.UserID)
	if identity == "" {
		identity = strings.TrimSpace(req.Identity)
	}
	roomName := strings.TrimSpace(req.RoomName)
	if identity == "" || roomName == "" {
		return TokenResult{}, ErrInvalidTokenRequest
	}

	if err := ValidateMetadata(req.Metadata); err != nil {
		return TokenResult{}, err
	}
	attrs, err := ValidateAttributes(req.Attributes)
	if err != nil {
		return TokenResult{}, err
	}
	sources, err := NormalizePublishSources(req.CanPublishSources)
	if err != nil {
		return TokenResult{}, err
	}

	displayName := strings.TrimSpace(req.DisplayName)
	if displayName == "" {
		displayName = identity
	}

	canPublish := true
	if req.CanPublish != nil {
		canPublish = *req.CanPublish
	}
	canSubscribe := true
	if req.CanSubscribe != nil {
		canSubscribe = *req.CanSubscribe
	}
	canPublishData := true
	if req.CanPublishData != nil {
		canPublishData = *req.CanPublishData
	}

	grant := &auth.VideoGrant{
		RoomJoin:          true,
		Room:              roomName,
		CanPublish:        &canPublish,
		CanSubscribe:      &canSubscribe,
		CanPublishData:    &canPublishData,
		CanPublishSources: sources,
		Hidden:            req.Hidden,
		Agent:             req.Agent,
		Recorder:          req.Recorder,
	}
	if req.CanUpdateOwnMetadata != nil {
		v := *req.CanUpdateOwnMetadata
		grant.CanUpdateOwnMetadata = &v
	}
	if req.CanSubscribeMetrics != nil {
		v := *req.CanSubscribeMetrics
		grant.CanSubscribeMetrics = &v
	}

	ttl := m.ttl
	if req.TTL > 0 {
		ttl = req.TTL
	}

	at := auth.NewAccessToken(m.apiKey, m.apiSecret).
		SetIdentity(identity).
		SetName(displayName).
		SetMetadata(req.Metadata).
		SetValidFor(ttl).
		SetVideoGrant(grant)
	if len(attrs) > 0 {
		at.SetAttributes(attrs)
	}

	token, err := at.ToJWT()
	if err != nil {
		return TokenResult{}, fmt.Errorf("sign livekit join token: %w", err)
	}

	issuedAt := m.now().UTC()
	ttlSeconds := int64(ttl / time.Second)
	if ttlSeconds <= 0 && ttl > 0 {
		ttlSeconds = 1
	}

	return TokenResult{
		Token:       token,
		Identity:    identity,
		DisplayName: displayName,
		RoomName:    roomName,
		ExpiresAt:   issuedAt.Add(ttl),
		IssuedAt:    issuedAt,
		TTLSeconds:  ttlSeconds,
	}, nil
}

// VerifyPreviousJoinToken verifies that rawToken is an HS256 LiveKit join JWT
// signed by this Minter's API key/secret for expectedIdentity and expectedRoom.
// Expired tokens remain accepted within DefaultPreviousTokenGraceWindow so
// long-sleeping clients can safely refresh without exposing raw tokens in errors.
func (m *Minter) VerifyPreviousJoinToken(rawToken, expectedIdentity, expectedRoom string) error {
	raw := strings.TrimSpace(rawToken)
	if strings.HasPrefix(strings.ToLower(raw), "bearer ") {
		raw = strings.TrimSpace(raw[len("bearer "):])
	}
	expectedIdentity = strings.TrimSpace(expectedIdentity)
	expectedRoom = strings.TrimSpace(expectedRoom)
	if raw == "" || expectedIdentity == "" || expectedRoom == "" {
		return ErrInvalidPreviousToken
	}

	parts := strings.Split(raw, ".")
	if len(parts) != 3 {
		return ErrInvalidPreviousToken
	}

	headerBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return ErrInvalidPreviousToken
	}
	var header struct {
		Alg string `json:"alg"`
	}
	if err := json.Unmarshal(headerBytes, &header); err != nil || header.Alg != "HS256" {
		return ErrInvalidPreviousToken
	}

	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return ErrInvalidPreviousToken
	}
	mac := hmac.New(sha256.New, []byte(m.apiSecret))
	_, _ = mac.Write([]byte(parts[0]))
	_, _ = mac.Write([]byte("."))
	_, _ = mac.Write([]byte(parts[1]))
	expectedSig := mac.Sum(nil)
	if subtle.ConstantTimeCompare(sigBytes, expectedSig) != 1 {
		return ErrInvalidPreviousToken
	}

	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return ErrInvalidPreviousToken
	}
	var claims struct {
		Iss   string `json:"iss"`
		Sub   string `json:"sub"`
		Exp   int64  `json:"exp"`
		Nbf   int64  `json:"nbf"`
		Video *struct {
			Room     string `json:"room"`
			RoomJoin bool   `json:"roomJoin"`
		} `json:"video"`
	}
	if err := json.Unmarshal(payloadBytes, &claims); err != nil {
		return ErrInvalidPreviousToken
	}
	if subtle.ConstantTimeCompare([]byte(claims.Iss), []byte(m.apiKey)) != 1 {
		return ErrInvalidPreviousToken
	}
	if claims.Sub != expectedIdentity {
		return ErrInvalidPreviousToken
	}
	if claims.Video == nil || !claims.Video.RoomJoin || claims.Video.Room != expectedRoom {
		return ErrInvalidPreviousToken
	}

	now := m.now().UTC()
	if claims.Nbf > 0 && time.Unix(claims.Nbf, 0).UTC().After(now.Add(previousTokenClockSkew)) {
		return ErrInvalidPreviousToken
	}
	if claims.Exp > 0 && now.After(time.Unix(claims.Exp, 0).UTC().Add(DefaultPreviousTokenGraceWindow)) {
		return ErrInvalidPreviousToken
	}
	return nil
}

// VerifyActiveJoinToken verifies that rawToken is a strictly unexpired HS256
// LiveKit join JWT signed by this Minter's API key/secret and returns its
// authenticated participant identity (sub) and room name (video.room).
func (m *Minter) VerifyActiveJoinToken(rawToken string) (string, string, error) {
	raw := strings.TrimSpace(rawToken)
	if strings.HasPrefix(strings.ToLower(raw), "bearer ") {
		raw = strings.TrimSpace(raw[len("bearer "):])
	}
	if raw == "" {
		return "", "", ErrInvalidPreviousToken
	}

	parts := strings.Split(raw, ".")
	if len(parts) != 3 {
		return "", "", ErrInvalidPreviousToken
	}

	headerBytes, err := base64.RawURLEncoding.DecodeString(parts[0])
	if err != nil {
		return "", "", ErrInvalidPreviousToken
	}
	var header struct {
		Alg string `json:"alg"`
	}
	if err := json.Unmarshal(headerBytes, &header); err != nil || header.Alg != "HS256" {
		return "", "", ErrInvalidPreviousToken
	}

	sigBytes, err := base64.RawURLEncoding.DecodeString(parts[2])
	if err != nil {
		return "", "", ErrInvalidPreviousToken
	}
	mac := hmac.New(sha256.New, []byte(m.apiSecret))
	_, _ = mac.Write([]byte(parts[0]))
	_, _ = mac.Write([]byte("."))
	_, _ = mac.Write([]byte(parts[1]))
	expectedSig := mac.Sum(nil)
	if subtle.ConstantTimeCompare(sigBytes, expectedSig) != 1 {
		return "", "", ErrInvalidPreviousToken
	}

	payloadBytes, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		return "", "", ErrInvalidPreviousToken
	}
	var claims struct {
		Iss   string `json:"iss"`
		Sub   string `json:"sub"`
		Exp   int64  `json:"exp"`
		Nbf   int64  `json:"nbf"`
		Video *struct {
			Room     string `json:"room"`
			RoomJoin bool   `json:"roomJoin"`
		} `json:"video"`
	}
	if err := json.Unmarshal(payloadBytes, &claims); err != nil {
		return "", "", ErrInvalidPreviousToken
	}
	if subtle.ConstantTimeCompare([]byte(claims.Iss), []byte(m.apiKey)) != 1 {
		return "", "", ErrInvalidPreviousToken
	}
	identity := strings.TrimSpace(claims.Sub)
	if identity == "" {
		return "", "", ErrInvalidPreviousToken
	}
	if claims.Video == nil || !claims.Video.RoomJoin || strings.TrimSpace(claims.Video.Room) == "" {
		return "", "", ErrInvalidPreviousToken
	}

	now := m.now().UTC()
	if claims.Nbf > 0 && time.Unix(claims.Nbf, 0).UTC().After(now.Add(previousTokenClockSkew)) {
		return "", "", ErrInvalidPreviousToken
	}
	if claims.Exp <= 0 || !now.Before(time.Unix(claims.Exp, 0).UTC()) {
		return "", "", ErrInvalidPreviousToken
	}
	return identity, strings.TrimSpace(claims.Video.Room), nil
}

// PeekWebhookAPIKey extracts the unverified JWT issuer (LiveKit API key) from
// a webhook Authorization header so a multi-node registry can select the unique
// verifier for signature checking. Callers MUST NOT trust any claim from the
// header until the selected Minter's Verify succeeds.
func PeekWebhookAPIKey(authHeader string) (string, error) {
	raw := strings.TrimSpace(authHeader)
	if raw == "" {
		return "", ErrInvalidWebhookAuth
	}
	if strings.HasPrefix(strings.ToLower(raw), "bearer ") {
		raw = strings.TrimSpace(raw[len("bearer "):])
	}
	if raw == "" {
		return "", ErrInvalidWebhookAuth
	}
	verifier, err := auth.ParseAPIToken(raw)
	if err != nil {
		return "", fmt.Errorf("%w: %v", ErrInvalidWebhookAuth, err)
	}
	apiKey := strings.TrimSpace(verifier.APIKey())
	if apiKey == "" {
		return "", ErrInvalidWebhookAuth
	}
	return apiKey, nil
}

// Verify checks a LiveKit webhook Authorization header JWT against the configured
// API key and secret, and validates the optional SHA-256 request body hash claim.
func (m *Minter) Verify(authHeader string, body []byte) error {
	raw := strings.TrimSpace(authHeader)
	if raw == "" {
		return ErrInvalidWebhookAuth
	}
	if strings.HasPrefix(strings.ToLower(raw), "bearer ") {
		raw = strings.TrimSpace(raw[len("bearer "):])
	}
	if raw == "" {
		return ErrInvalidWebhookAuth
	}

	verifier, err := auth.ParseAPIToken(raw)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrInvalidWebhookAuth, err)
	}
	if verifier.APIKey() != m.apiKey {
		return fmt.Errorf("%w: unexpected api key", ErrInvalidWebhookAuth)
	}

	_, claims, err := verifier.Verify(m.apiSecret)
	if err != nil {
		return fmt.Errorf("%w: %v", ErrInvalidWebhookAuth, err)
	}

	if claims != nil && claims.Sha256 != "" {
		sum := sha256.Sum256(body)
		encoded := base64.StdEncoding.EncodeToString(sum[:])
		if subtle.ConstantTimeCompare([]byte(encoded), []byte(claims.Sha256)) != 1 {
			return ErrBodyHashMismatch
		}
	}
	return nil
}
