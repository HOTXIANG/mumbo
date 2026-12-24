package livekit

import (
	"context"
	"errors"
	"fmt"
	"strings"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
)

// UpdateRoomMetadata updates the LiveKit room's metadata via RoomService.UpdateRoomMetadata.
// Note that LiveKit skips updating metadata if an empty string is sent in the RPC payload.
func (m *TwirpRoomManager) UpdateRoomMetadata(ctx context.Context, roomName, metadata string) (*RoomSnapshot, error) {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return nil, errors.New("room name must not be empty")
	}
	if err := ValidateMetadata(metadata); err != nil {
		return nil, err
	}

	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}

	var updated *RoomSnapshot
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		room, err := m.client.UpdateRoomMetadata(callCtx, &lkproto.UpdateRoomMetadataRequest{
			Room:     roomName,
			Metadata: metadata,
		})
		if err != nil {
			if isTwirpCode(err, twirp.NotFound) {
				return fmt.Errorf("%w: %w", ErrRoomNotFound, err)
			}
			return err
		}
		if room != nil {
			snap := RoomSnapshot{
				Name:            room.GetName(),
				NumParticipants: room.GetNumParticipants(),
				MaxParticipants: room.GetMaxParticipants(),
				Metadata:        room.GetMetadata(),
			}
			updated = &snap
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return updated, nil
}

// UpdateSubscriptions forcibly subscribes or unsubscribes a participant to/from
// the given track SIDs via RoomService.UpdateSubscriptions.
func (m *TwirpRoomManager) UpdateSubscriptions(ctx context.Context, roomName, identity string, trackSIDs []string, subscribe bool) error {
	roomName = strings.TrimSpace(roomName)
	identity = strings.TrimSpace(identity)
	if roomName == "" {
		return fmt.Errorf("%w: room name must not be empty", ErrInvalidSubscriptionRequest)
	}
	if identity == "" {
		return fmt.Errorf("%w: participant identity must not be empty", ErrInvalidSubscriptionRequest)
	}
	normalizedSIDs, err := normalizeTrackSIDs(trackSIDs)
	if err != nil {
		return err
	}

	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	return m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		_, err := m.client.UpdateSubscriptions(callCtx, &lkproto.UpdateSubscriptionsRequest{
			Room:      roomName,
			Identity:  identity,
			TrackSids: normalizedSIDs,
			Subscribe: subscribe,
		})
		if isTwirpCode(err, twirp.NotFound) {
			return fmt.Errorf("%w: %w", ErrParticipantNotFound, err)
		}
		return err
	})
}

func normalizeTrackSIDs(trackSIDs []string) ([]string, error) {
	if len(trackSIDs) == 0 {
		return nil, fmt.Errorf("%w: at least one track SID is required", ErrInvalidSubscriptionRequest)
	}
	seen := make(map[string]struct{}, len(trackSIDs))
	out := make([]string, 0, len(trackSIDs))
	for _, raw := range trackSIDs {
		sid := strings.TrimSpace(raw)
		if sid == "" {
			return nil, fmt.Errorf("%w: track SID must not be empty", ErrInvalidSubscriptionRequest)
		}
		if _, dup := seen[sid]; dup {
			continue
		}
		seen[sid] = struct{}{}
		out = append(out, sid)
	}
	return out, nil
}
