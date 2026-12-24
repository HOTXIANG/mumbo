package livekit

import (
	"context"
	"errors"
	"fmt"
	"log/slog"
	"strings"
	"time"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
)

const (
	// ChannelSwitchRPCMethod is the LiveKit PerformRpc method name used to
	// instruct a client to perform an OSS-safe fast channel switch.
	ChannelSwitchRPCMethod = "mumbo.channel.switch"
	// DefaultRPCTimeoutMs is the default response timeout passed to PerformRpc.
	DefaultRPCTimeoutMs uint32 = 5000
	// MaxRPCPayloadBytes matches LiveKit v1.14.1's DataChannelRpcMaxPayloadBytes (15 KiB).
	MaxRPCPayloadBytes = 15360
	// MaxChannelSwitchTokenTTL caps the lifetime of JWTs embedded in mumbo.channel.switch RPC payloads.
	MaxChannelSwitchTokenTTL = 60 * time.Second
	// DefaultChannelSwitchTokenTTL is the default short TTL minted for mumbo.channel.switch commands.
	DefaultChannelSwitchTokenTTL = 60 * time.Second
	// MoveModeSFU indicates LiveKit's RoomService.MoveParticipant completed the move directly.
	MoveModeSFU = "sfu_move"
	// MoveModeRPCSwitch indicates the control plane fell back to PerformRpc(mumbo.channel.switch).
	MoveModeRPCSwitch = "rpc_switch"
)

var (
	// ErrInvalidRPCRequest indicates missing or oversized PerformRpc parameters.
	ErrInvalidRPCRequest = errors.New("invalid livekit RPC request")
	// ErrRPCTimeout indicates the remote participant or SFU timed out responding to PerformRpc.
	ErrRPCTimeout = errors.New("livekit RPC timed out")
	// ErrInvalidChannelSwitchTTL indicates a requested channel-switch token TTL is non-positive or exceeds 60s.
	ErrInvalidChannelSwitchTTL = errors.New("channel switch token TTL must be between 1s and 60s")
	// ErrPrivilegedChannelSwitchToken rejects Hidden/Agent/Recorder flags on short-lived channel-switch tokens.
	ErrPrivilegedChannelSwitchToken = errors.New("channel switch token must not grant privileged flags")
)

// ChannelSwitchPayload is the JSON payload carried by PerformRpc("mumbo.channel.switch").
// Its String and LogValue implementations strictly redact Token so raw JWTs are
// never written to logs, errors, or event buffers.
type ChannelSwitchPayload struct {
	RequestID       string    `json:"request_id"`
	SourceRoom      string    `json:"source_room"`
	TargetChannelID string    `json:"target_channel_id"`
	TargetRoomName  string    `json:"target_room_name"`
	URL             string    `json:"url"`
	Token           string    `json:"token"`
	Reason          string    `json:"reason,omitempty"`
	IssuedAt        time.Time `json:"issued_at"`
	ExpiresAt       time.Time `json:"expires_at"`
}

// String returns a redacted summary safe for error messages and debug printing.
func (p ChannelSwitchPayload) String() string {
	return fmt.Sprintf(
		"ChannelSwitchPayload{request_id=%q source_room=%q target_channel_id=%q target_room_name=%q url=%q token=<redacted> expires_at=%s}",
		p.RequestID,
		p.SourceRoom,
		p.TargetChannelID,
		p.TargetRoomName,
		p.URL,
		p.ExpiresAt.UTC().Format(time.RFC3339),
	)
}

// LogValue redacts Token when logged via log/slog.
func (p ChannelSwitchPayload) LogValue() slog.Value {
	return slog.GroupValue(
		slog.String("request_id", p.RequestID),
		slog.String("source_room", p.SourceRoom),
		slog.String("target_channel_id", p.TargetChannelID),
		slog.String("target_room_name", p.TargetRoomName),
		slog.String("url", p.URL),
		slog.String("token", "<redacted>"),
		slog.Time("issued_at", p.IssuedAt.UTC()),
		slog.Time("expires_at", p.ExpiresAt.UTC()),
	)
}

// ChannelSwitchAck is the optional JSON response returned by clients handling mumbo.channel.switch.
type ChannelSwitchAck struct {
	Accepted        bool   `json:"accepted"`
	RequestID       string `json:"request_id"`
	TargetChannelID string `json:"target_channel_id,omitempty"`
	TargetRoomName  string `json:"target_room_name,omitempty"`
	ErrorCode       string `json:"error_code,omitempty"`
	Message         string `json:"message,omitempty"`
}

// ShortLivedTokenMinter is optionally implemented by TokenMinter implementations
// (including *Minter) that support explicit short TTLs for channel-switch RPC tokens.
type ShortLivedTokenMinter interface {
	MintJoinTokenWithTTL(req TokenRequest, ttl time.Duration) (TokenResult, error)
}

// MintJoinTokenWithTTL mints a signed LiveKit join token with an explicit TTL
// capped at MaxChannelSwitchTokenTTL (60s) for OSS-safe channel switch RPCs.
// Privileged flags (Hidden, Agent, Recorder) are always rejected or cleared by callers
// of channel-switch flows; this helper enforces only the strict TTL bound and delegates
// metadata/attribute/source validation to the same rules as MintJoinToken.
func (m *Minter) MintJoinTokenWithTTL(req TokenRequest, ttl time.Duration) (TokenResult, error) {
	if ttl <= 0 || ttl > MaxChannelSwitchTokenTTL {
		return TokenResult{}, fmt.Errorf("%w: got %s", ErrInvalidChannelSwitchTTL, ttl)
	}
	if req.Hidden || req.Agent || req.Recorder {
		return TokenResult{}, ErrPrivilegedChannelSwitchToken
	}
	clone := *m
	clone.ttl = ttl
	return clone.MintJoinToken(req)
}

// PerformRpc invokes LiveKit RoomService.PerformRpc to send an RPC request from
// the control plane to a connected participant. This RPC is implemented in OSS
// livekit-server v1.14.1 (unlike Cloud-only MoveParticipant/ForwardParticipant).
//
// PerformRpc is intentionally executed without automatic retries so a timeout
// after delivery cannot trigger duplicate channel switches on the client.
// Returned error strings never include the RPC payload.
func (m *TwirpRoomManager) PerformRpc(
	ctx context.Context,
	roomName, destinationIdentity, method, payload string,
	responseTimeoutMs uint32,
) (string, error) {
	roomName = strings.TrimSpace(roomName)
	destinationIdentity = strings.TrimSpace(destinationIdentity)
	method = strings.TrimSpace(method)
	if roomName == "" {
		return "", fmt.Errorf("%w: room name must not be empty", ErrInvalidRPCRequest)
	}
	if destinationIdentity == "" {
		return "", fmt.Errorf("%w: destination identity must not be empty", ErrInvalidRPCRequest)
	}
	if method == "" {
		return "", fmt.Errorf("%w: method must not be empty", ErrInvalidRPCRequest)
	}
	if len(payload) > MaxRPCPayloadBytes {
		return "", fmt.Errorf("%w: payload exceeds %d bytes", ErrInvalidRPCRequest, MaxRPCPayloadBytes)
	}
	if responseTimeoutMs == 0 {
		responseTimeoutMs = DefaultRPCTimeoutMs
	}
	if err := ctx.Err(); err != nil {
		if errors.Is(err, context.DeadlineExceeded) {
			return "", fmt.Errorf("%w: %w", ErrRPCTimeout, err)
		}
		return "", err
	}

	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	callCtx, err := m.withAuthHeader(ctx, grant)
	if err != nil {
		return "", err
	}

	resp, err := m.client.PerformRpc(callCtx, &lkproto.PerformRpcRequest{
		Room:                roomName,
		DestinationIdentity: destinationIdentity,
		Method:              method,
		Payload:             payload,
		ResponseTimeoutMs:   responseTimeoutMs,
	})
	if err != nil {
		return "", mapPerformRPCError(err)
	}
	if resp == nil {
		return "", nil
	}
	return resp.GetPayload(), nil
}

// isUnsupportedRPCError reports whether err represents a Twirp Unimplemented
// response or LiveKit OSS v1.14.1's plain errors.New("not implemented") stub
// returned by MoveParticipant / ForwardParticipant.
func isUnsupportedRPCError(err error) bool {
	if err == nil {
		return false
	}
	if errors.Is(err, ErrUnsupportedRPC) || isTwirpCode(err, twirp.Unimplemented) {
		return true
	}
	return strings.Contains(strings.ToLower(err.Error()), "not implemented")
}

func mapPerformRPCError(err error) error {
	switch {
	case isTwirpCode(err, twirp.NotFound):
		return fmt.Errorf("%w: %w", ErrParticipantNotFound, err)
	case isUnsupportedRPCError(err):
		return fmt.Errorf("%w: %w", ErrUnsupportedRPC, err)
	case errors.Is(err, context.DeadlineExceeded), isTwirpCode(err, twirp.DeadlineExceeded):
		return fmt.Errorf("%w: %w", ErrRPCTimeout, err)
	default:
		msg := strings.ToLower(err.Error())
		if strings.Contains(msg, "response timeout") || strings.Contains(msg, "connection timeout") || strings.Contains(msg, "deadline exceeded") {
			return fmt.Errorf("%w: %w", ErrRPCTimeout, err)
		}
		if strings.Contains(msg, "recipient not found") || strings.Contains(msg, "participant not found") {
			return fmt.Errorf("%w: %w", ErrParticipantNotFound, err)
		}
		return err
	}
}
