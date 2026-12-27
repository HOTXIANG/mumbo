package api

import (
	"context"
	"crypto/rand"
	"encoding/hex"
	"encoding/json"
	"errors"
	"fmt"
	"net/http"
	"strings"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
)

const (
	// channelSwitchRPCCallTimeout exceeds DefaultRPCTimeoutMs (5s) so LiveKit's
	// response timeout reports cleanly without premature HTTP context cancellation.
	channelSwitchRPCCallTimeout = 6 * time.Second
	maxAckErrorCodeLen          = 48
)

func (s *Server) moveParticipantViaRPC(
	w http.ResponseWriter,
	r *http.Request,
	sourceRoom, identity string,
	target channel.Channel,
	reason, actor, actorRole string,
	targetPerms *acl.EffectivePermissions,
) {
	shortMinter, ok := s.minter.(livekit.ShortLivedTokenMinter)
	if !ok || s.minter == nil {
		writeError(w, http.StatusNotImplemented, "livekit_rpc_unsupported",
			"MoveParticipant RPC is not supported by the connected LiveKit SFU and short-lived token minting is unavailable for rpc_switch fallback")
		return
	}

	displayName := s.lookupParticipantDisplayName(sourceRoom, identity)
	tokenReq := livekit.TokenRequest{
		Identity:    identity,
		DisplayName: displayName,
		RoomName:    target.RoomName(),
	}
	if targetPerms != nil {
		canPublishSources := targetPerms.PublishSources()
		canPublishVal := targetPerms.CanPublish()
		canPublishDataVal := targetPerms.CanPublishData()
		var canSubscribe *bool
		if s.presence != nil {
			mod, ok := s.presence.GetModerationState(sourceRoom, identity)
			if !ok {
				mod, ok = s.presence.GetModerationState(target.RoomName(), identity)
			}
			if ok {
				if mod.Deafened {
					sub := false
					canPublishVal = false
					canSubscribe = &sub
				} else if mod.Muted {
					canPublishVal = false
				}
			}
		}
		tokenReq.CanPublish = &canPublishVal
		tokenReq.CanSubscribe = canSubscribe
		tokenReq.CanPublishData = &canPublishDataVal
		tokenReq.CanPublishSources = canPublishSources
	}
	tokenRes, err := shortMinter.MintJoinTokenWithTTL(tokenReq, livekit.DefaultChannelSwitchTokenTTL)
	if err != nil {
		s.metrics.RecordTokenMint(false)
		s.logger.Error("mint channel switch token failed",
			"source_room", sourceRoom,
			"target_channel_id", target.ID,
			"identity", identity,
			"error", err,
		)
		writeError(w, http.StatusInternalServerError, "token_mint_failed", "failed to issue short-lived channel switch token")
		return
	}
	s.metrics.RecordTokenMint(true)

	requestID, err := newChannelSwitchRequestID()
	if err != nil {
		s.logger.Error("generate channel switch request id failed", "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to generate switch request id")
		return
	}

	issuedAt := tokenRes.ExpiresAt.UTC().Add(-livekit.DefaultChannelSwitchTokenTTL)
	payload := livekit.ChannelSwitchPayload{
		RequestID:       requestID,
		SourceRoom:      sourceRoom,
		TargetChannelID: target.ID,
		TargetRoomName:  target.RoomName(),
		URL:             s.cfg.LiveKitURL,
		Token:           tokenRes.Token,
		Reason:          reason,
		IssuedAt:        issuedAt,
		ExpiresAt:       tokenRes.ExpiresAt.UTC(),
	}
	rawPayload, err := json.Marshal(payload)
	if err != nil {
		s.logger.Error("marshal channel switch payload failed", "request_id", requestID, "error", err)
		writeError(w, http.StatusInternalServerError, "internal_error", "failed to encode channel switch command")
		return
	}

	rpcCtx, cancel := context.WithTimeout(r.Context(), channelSwitchRPCCallTimeout)
	defer cancel()
	ackRaw, err := s.rooms.PerformRpc(
		rpcCtx,
		sourceRoom,
		identity,
		livekit.ChannelSwitchRPCMethod,
		string(rawPayload),
		livekit.DefaultRPCTimeoutMs,
	)
	if err != nil {
		writeChannelSwitchRPCError(w, s.logger, sourceRoom, identity, target.ID, requestID, err)
		return
	}

	if err := validateChannelSwitchAck(ackRaw, requestID); err != nil {
		s.logger.Warn("client rejected channel switch RPC",
			"source_room", sourceRoom,
			"target_channel_id", target.ID,
			"identity", identity,
			"request_id", requestID,
		)
		writeError(w, http.StatusConflict, "rpc_switch_rejected", err.Error())
		return
	}

	// Never record the raw JWT token in event logs, audit records, or HTTP responses.
	s.metrics.RecordModerationAction("move")
	s.emitAudit(r.Context(), AuditEntry{
		Action:     "participant_moved",
		Actor:      actor,
		ActorRole:  actorRole,
		TargetType: "participant",
		TargetID:   identity,
		RoomName:   sourceRoom,
		Reason:     reason,
		Metadata: map[string]any{
			"target_channel_id": target.ID,
			"destination_room":  target.RoomName(),
			"move_mode":         livekit.MoveModeRPCSwitch,
			"request_id":        requestID,
		},
	})
	writeJSON(w, http.StatusOK, adminModerationResponse{
		RoomName:        sourceRoom,
		Identity:        identity,
		Action:          "move",
		Reason:          reason,
		OK:              true,
		TargetChannelID: target.ID,
		DestinationRoom: target.RoomName(),
		MoveMode:        livekit.MoveModeRPCSwitch,
		RequestID:       requestID,
	})
}

func (s *Server) lookupParticipantDisplayName(roomName, identity string) string {
	if s.presence != nil {
		if rp, ok := s.presence.RoomSnapshot(roomName); ok {
			for _, p := range rp.Participants {
				if p.Identity == identity && strings.TrimSpace(p.DisplayName) != "" {
					return p.DisplayName
				}
			}
		}
	}
	return identity
}

func newChannelSwitchRequestID() (string, error) {
	var b [16]byte
	if _, err := rand.Read(b[:]); err != nil {
		return "", err
	}
	return fmt.Sprintf("sw_%s_%d", hex.EncodeToString(b[:]), time.Now().UTC().UnixMilli()), nil
}

func validateChannelSwitchAck(raw, expectedRequestID string) error {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return nil
	}
	var ack livekit.ChannelSwitchAck
	if err := json.Unmarshal([]byte(trimmed), &ack); err != nil {
		return errors.New("client returned malformed channel switch acknowledgement")
	}
	if ack.RequestID != "" && ack.RequestID != expectedRequestID {
		return errors.New("client channel switch acknowledgement request_id mismatch")
	}
	if !ack.Accepted {
		if code := sanitizeAckErrorCode(ack.ErrorCode); code != "" {
			return fmt.Errorf("client rejected channel switch (%s)", code)
		}
		return errors.New("client rejected channel switch")
	}
	return nil
}

func sanitizeAckErrorCode(raw string) string {
	trimmed := strings.TrimSpace(raw)
	if trimmed == "" {
		return ""
	}
	if len(trimmed) > maxAckErrorCodeLen {
		trimmed = trimmed[:maxAckErrorCodeLen]
	}
	var b strings.Builder
	b.Grow(len(trimmed))
	for i := range len(trimmed) {
		ch := trimmed[i]
		if (ch >= 'a' && ch <= 'z') || (ch >= 'A' && ch <= 'Z') || (ch >= '0' && ch <= '9') || ch == '_' || ch == '-' {
			b.WriteByte(ch)
		}
	}
	return b.String()
}

func writeChannelSwitchRPCError(
	w http.ResponseWriter,
	logger interface{ Error(string, ...any) },
	sourceRoom, identity, targetChannelID, requestID string,
	err error,
) {
	switch {
	case errors.Is(err, livekit.ErrParticipantNotFound):
		writeError(w, http.StatusNotFound, "participant_not_found", "participant not found in live room")
	case errors.Is(err, livekit.ErrRPCTimeout):
		writeError(w, http.StatusGatewayTimeout, "rpc_timeout", "channel switch RPC timed out waiting for participant response")
	case errors.Is(err, livekit.ErrUnsupportedRPC):
		writeError(w, http.StatusNotImplemented, "livekit_rpc_unsupported", "PerformRpc is not supported by the connected LiveKit SFU")
	default:
		if logger != nil {
			logger.Error("livekit channel switch RPC failed",
				"source_room", sourceRoom,
				"target_channel_id", targetChannelID,
				"identity", identity,
				"request_id", requestID,
				"error", err,
			)
		}
		writeError(w, http.StatusBadGateway, "livekit_error", "LiveKit channel switch RPC failed")
	}
}
