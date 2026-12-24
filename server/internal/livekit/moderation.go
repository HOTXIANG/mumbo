package livekit

import (
	"context"
	"errors"
	"fmt"
	"maps"
	"strings"
	"time"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
)

var (
	// ErrParticipantNotFound indicates the target participant (or room) was not found in LiveKit.
	ErrParticipantNotFound = errors.New("livekit participant not found")
	// ErrUnsupportedRPC indicates the connected LiveKit SFU does not implement the requested RPC.
	ErrUnsupportedRPC = errors.New("livekit RPC not supported by SFU")
)

// ParticipantPermissionUpdate specifies partial permission updates for a participant.
// Nil fields preserve existing values fetched from LiveKit when updating permissions.
// Set SetPublishSources=true to replace canPublishSources (including clearing it when empty).
type ParticipantPermissionUpdate struct {
	CanSubscribe      *bool
	CanPublish        *bool
	CanPublishData    *bool
	CanUpdateMeta     *bool
	CanPublishSources []string
	SetPublishSources bool
}

// UpdateParticipantRequest captures parameters for LiveKit RoomService.UpdateParticipant.
type UpdateParticipantRequest struct {
	RoomName   string
	Identity   string
	Name       string
	Metadata   string
	Permission *ParticipantPermissionUpdate
	Attributes map[string]string
}

// RemoveParticipant kicks a participant from a LiveKit room via RoomService.RemoveParticipant.
func (m *TwirpRoomManager) RemoveParticipant(ctx context.Context, roomName, identity string) error {
	roomName = strings.TrimSpace(roomName)
	identity = strings.TrimSpace(identity)
	if roomName == "" {
		return errors.New("room name must not be empty")
	}
	if identity == "" {
		return errors.New("participant identity must not be empty")
	}

	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	return m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		_, err := m.client.RemoveParticipant(callCtx, &lkproto.RoomParticipantIdentity{
			Room:     roomName,
			Identity: identity,
		})
		if isTwirpCode(err, twirp.NotFound) {
			return fmt.Errorf("%w: %w", ErrParticipantNotFound, err)
		}
		return err
	})
}

// TakeoverParticipant disconnects an existing participant session from roomName
// prior to issuing a replacement join token. When revokeBefore is non-zero,
// LiveKit's revoke_token_ts cutoff is also applied so superseded JWTs cannot
// reconnect. Missing participants or uncreated rooms are treated as success.
func (m *TwirpRoomManager) TakeoverParticipant(ctx context.Context, roomName, identity string, revokeBefore time.Time) error {
	roomName = strings.TrimSpace(roomName)
	identity = strings.TrimSpace(identity)
	if roomName == "" {
		return errors.New("room name must not be empty")
	}
	if identity == "" {
		return errors.New("participant identity must not be empty")
	}

	if !revokeBefore.IsZero() {
		err := m.RevokeParticipantTokens(ctx, TokenRevocationRequest{
			RoomName:     roomName,
			Identity:     identity,
			RevokeBefore: revokeBefore,
		})
		if IsUncreatedRoomError(err) || errors.Is(err, ErrParticipantNotFound) {
			return nil
		}
		return err
	}

	err := m.RemoveParticipant(ctx, roomName, identity)
	if errors.Is(err, ErrParticipantNotFound) || IsUncreatedRoomError(err) {
		return nil
	}
	return err
}

// MutePublishedTrack mutes or unmutes a specific published track via RoomService.MutePublishedTrack.
func (m *TwirpRoomManager) MutePublishedTrack(ctx context.Context, roomName, identity, trackSID string, muted bool) error {
	roomName = strings.TrimSpace(roomName)
	identity = strings.TrimSpace(identity)
	trackSID = strings.TrimSpace(trackSID)
	if roomName == "" {
		return errors.New("room name must not be empty")
	}
	if identity == "" {
		return errors.New("participant identity must not be empty")
	}
	if trackSID == "" {
		return errors.New("track SID must not be empty")
	}

	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	return m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		_, err := m.client.MutePublishedTrack(callCtx, &lkproto.MuteRoomTrackRequest{
			Room:     roomName,
			Identity: identity,
			TrackSid: trackSID,
			Muted:    muted,
		})
		if isTwirpCode(err, twirp.NotFound) {
			return fmt.Errorf("%w: %w", ErrParticipantNotFound, err)
		}
		return err
	})
}

// UpdateParticipant updates participant metadata, attributes, name, or permissions
// via RoomService.UpdateParticipant. When Permission has unset fields, existing
// permissions are fetched first via GetParticipant so unrelated grants are preserved.
func (m *TwirpRoomManager) UpdateParticipant(ctx context.Context, req UpdateParticipantRequest) (*ParticipantSnapshot, error) {
	roomName := strings.TrimSpace(req.RoomName)
	identity := strings.TrimSpace(req.Identity)
	if roomName == "" {
		return nil, errors.New("room name must not be empty")
	}
	if identity == "" {
		return nil, errors.New("participant identity must not be empty")
	}

	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}

	var updated *ParticipantSnapshot
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		var perm *lkproto.ParticipantPermission
		if req.Permission != nil {
			var err error
			perm, err = m.mergeParticipantPermission(callCtx, roomName, identity, req.Permission)
			if err != nil {
				return err
			}
		}

		rpcReq := &lkproto.UpdateParticipantRequest{
			Room:       roomName,
			Identity:   identity,
			Name:       req.Name,
			Metadata:   req.Metadata,
			Permission: perm,
		}
		if len(req.Attributes) > 0 {
			rpcReq.Attributes = maps.Clone(req.Attributes)
		}

		info, err := m.client.UpdateParticipant(callCtx, rpcReq)
		if err != nil {
			if isTwirpCode(err, twirp.NotFound) {
				return fmt.Errorf("%w: %w", ErrParticipantNotFound, err)
			}
			return err
		}
		if info != nil {
			snap := participantSnapshotFromProto(roomName, info)
			updated = &snap
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return updated, nil
}

// MoveParticipant moves a connected participant to another LiveKit room via
// RoomService.MoveParticipant.
func (m *TwirpRoomManager) MoveParticipant(ctx context.Context, roomName, identity, destinationRoom string) error {
	roomName = strings.TrimSpace(roomName)
	identity = strings.TrimSpace(identity)
	destinationRoom = strings.TrimSpace(destinationRoom)
	if roomName == "" {
		return errors.New("room name must not be empty")
	}
	if identity == "" {
		return errors.New("participant identity must not be empty")
	}
	if destinationRoom == "" {
		return errors.New("destination room must not be empty")
	}

	grant := &auth.VideoGrant{
		RoomAdmin:       true,
		Room:            roomName,
		DestinationRoom: destinationRoom,
	}
	return m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		_, err := m.client.MoveParticipant(callCtx, &lkproto.MoveParticipantRequest{
			Room:            roomName,
			Identity:        identity,
			DestinationRoom: destinationRoom,
		})
		if isTwirpCode(err, twirp.NotFound) {
			return fmt.Errorf("%w: %w", ErrParticipantNotFound, err)
		}
		if isUnsupportedRPCError(err) {
			return fmt.Errorf("%w: %w", ErrUnsupportedRPC, err)
		}
		return err
	})
}

func (m *TwirpRoomManager) mergeParticipantPermission(
	ctx context.Context,
	roomName, identity string,
	patch *ParticipantPermissionUpdate,
) (*lkproto.ParticipantPermission, error) {
	base := &lkproto.ParticipantPermission{
		CanSubscribe:   true,
		CanPublish:     true,
		CanPublishData: true,
	}
	needsFetch := patch.CanSubscribe == nil ||
		patch.CanPublish == nil ||
		patch.CanPublishData == nil ||
		patch.CanUpdateMeta == nil

	if needsFetch {
		info, err := m.client.GetParticipant(ctx, &lkproto.RoomParticipantIdentity{
			Room:     roomName,
			Identity: identity,
		})
		if err != nil {
			if isTwirpCode(err, twirp.NotFound) {
				return nil, fmt.Errorf("%w: %w", ErrParticipantNotFound, err)
			}
			return nil, err
		}
		if existing := info.GetPermission(); existing != nil {
			base = &lkproto.ParticipantPermission{
				CanSubscribe:            existing.GetCanSubscribe(),
				CanPublish:              existing.GetCanPublish(),
				CanPublishData:          existing.GetCanPublishData(),
				CanPublishSources:       append([]lkproto.TrackSource(nil), existing.GetCanPublishSources()...),
				Hidden:                  existing.GetHidden(),
				CanUpdateMetadata:       existing.GetCanUpdateMetadata(),
				CanSubscribeMetrics:     existing.GetCanSubscribeMetrics(),
				CanManageAgentSession:   existing.GetCanManageAgentSession(),
				CanReceiveSensitiveData: append([]lkproto.SensitivityClass(nil), existing.GetCanReceiveSensitiveData()...),
			}
		}
	}

	if patch.CanSubscribe != nil {
		base.CanSubscribe = *patch.CanSubscribe
	}
	if patch.CanPublish != nil {
		base.CanPublish = *patch.CanPublish
	}
	if patch.CanPublishData != nil {
		base.CanPublishData = *patch.CanPublishData
	}
	if patch.CanUpdateMeta != nil {
		base.CanUpdateMetadata = *patch.CanUpdateMeta
	}
	if patch.SetPublishSources {
		normSources, err := NormalizePublishSources(patch.CanPublishSources)
		if err != nil {
			return nil, err
		}
		if len(normSources) == 0 {
			base.CanPublishSources = nil
		} else {
			protoSources := make([]lkproto.TrackSource, 0, len(normSources))
			for _, name := range normSources {
				protoSources = append(protoSources, validPublishSources[name])
			}
			base.CanPublishSources = protoSources
		}
	}
	return base, nil
}

func participantSnapshotFromProto(roomName string, p *lkproto.ParticipantInfo) ParticipantSnapshot {
	displayName := strings.TrimSpace(p.GetName())
	if displayName == "" {
		displayName = p.GetIdentity()
	}
	canSubscribe := true
	canPublish := true
	canPublishData := true
	var canPublishSources []string
	var canUpdateMetadata bool
	var canSubscribeMetrics bool
	var hidden bool
	var agent bool
	var recorder bool
	if perm := p.GetPermission(); perm != nil {
		canSubscribe = perm.GetCanSubscribe()
		canPublish = perm.GetCanPublish()
		canPublishData = perm.GetCanPublishData()
		if rawSources := perm.GetCanPublishSources(); len(rawSources) > 0 {
			canPublishSources = make([]string, 0, len(rawSources))
			for _, src := range rawSources {
				canPublishSources = append(canPublishSources, strings.ToLower(src.String()))
			}
		}
		canUpdateMetadata = perm.GetCanUpdateMetadata()
		canSubscribeMetrics = perm.GetCanSubscribeMetrics()
		hidden = perm.GetHidden()
		agent = perm.GetAgent()       //nolint:staticcheck // preserve legacy LiveKit permission flag alongside ParticipantInfo.kind
		recorder = perm.GetRecorder() //nolint:staticcheck // preserve legacy LiveKit permission flag
	}
	if p.GetKind() == lkproto.ParticipantInfo_AGENT {
		agent = true
	}
	var attrs map[string]string
	if rawAttrs := p.GetAttributes(); len(rawAttrs) > 0 {
		attrs = maps.Clone(rawAttrs)
	}
	var audioTracks []TrackSnapshot
	var allTracks []TrackSnapshot
	for _, t := range p.GetTracks() {
		if t == nil {
			continue
		}
		sid := strings.TrimSpace(t.GetSid())
		if sid == "" {
			continue
		}
		snap := TrackSnapshot{
			SID:    sid,
			Type:   strings.ToLower(t.GetType().String()),
			Source: strings.ToLower(t.GetSource().String()),
			Muted:  t.GetMuted(),
		}
		allTracks = append(allTracks, snap)
		if t.GetType() == lkproto.TrackType_AUDIO {
			snap.Type = "audio"
			audioTracks = append(audioTracks, snap)
		}
	}
	return ParticipantSnapshot{
		Identity:            p.GetIdentity(),
		Name:                displayName,
		RoomName:            roomName,
		Metadata:            p.GetMetadata(),
		Attributes:          attrs,
		IsMuted:             participantAudioMuted(p),
		CanSubscribe:        canSubscribe,
		CanPublish:          canPublish,
		CanPublishData:      canPublishData,
		CanPublishSources:   canPublishSources,
		CanUpdateMetadata:   canUpdateMetadata,
		CanSubscribeMetrics: canSubscribeMetrics,
		Hidden:              hidden,
		Agent:               agent,
		Recorder:            recorder,
		AudioTracks:         audioTracks,
		Tracks:              allTracks,
		JoinedAt:            participantJoinedAt(p),
	}
}
