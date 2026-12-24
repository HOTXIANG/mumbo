package livekit

import (
	"context"
	"errors"
	"fmt"
	"strings"
	"time"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
)

var (
	// ErrInvalidEgressRequest is returned when an Egress RPC request fails validation.
	ErrInvalidEgressRequest = errors.New("invalid egress request")
	// ErrEgressNotFound is returned when the target Egress session does not exist.
	ErrEgressNotFound = errors.New("egress not found")
)

// EgressS3Config carries optional S3-compatible upload credentials for Egress file output.
// Credentials are forwarded to LiveKit over Twirp and must never be logged or echoed.
type EgressS3Config struct {
	AccessKey      string
	Secret         string
	Region         string
	Endpoint       string
	Bucket         string
	ForcePathStyle bool
}

// StartRoomCompositeEgressRequest configures a Room Composite Egress recording job.
type StartRoomCompositeEgressRequest struct {
	RoomName  string
	Layout    string
	AudioOnly bool
	Filepath  string
	FileType  string
	S3        *EgressS3Config
}

// EgressSnapshot captures safe, non-secret metadata for a LiveKit Egress job.
type EgressSnapshot struct {
	EgressID  string    `json:"egress_id"`
	RoomName  string    `json:"room_name"`
	Status    string    `json:"status"`
	Error     string    `json:"error,omitempty"`
	StartedAt time.Time `json:"started_at,omitempty"`
	EndedAt   time.Time `json:"ended_at,omitempty"`
	UpdatedAt time.Time `json:"updated_at,omitempty"`
}

// EgressManager manages LiveKit Egress recording jobs via Twirp RPCs.
type EgressManager interface {
	StartRoomCompositeEgress(ctx context.Context, req StartRoomCompositeEgressRequest) (*EgressSnapshot, error)
	StopEgress(ctx context.Context, egressID string) (*EgressSnapshot, error)
	ListEgress(ctx context.Context, roomName string, activeOnly bool) ([]EgressSnapshot, error)
}

var _ EgressManager = (*TwirpRoomManager)(nil)

// StartRoomCompositeEgress starts a room composite recording via Egress.StartRoomCompositeEgress.
func (m *TwirpRoomManager) StartRoomCompositeEgress(ctx context.Context, req StartRoomCompositeEgressRequest) (*EgressSnapshot, error) {
	roomName := strings.TrimSpace(req.RoomName)
	if roomName == "" {
		return nil, fmt.Errorf("%w: room name must not be empty", ErrInvalidEgressRequest)
	}
	fileType, err := parseEncodedFileType(req.FileType)
	if err != nil {
		return nil, err
	}

	fileOutput := &lkproto.EncodedFileOutput{
		FileType: fileType,
		Filepath: strings.TrimSpace(req.Filepath),
	}
	if req.S3 != nil {
		bucket := strings.TrimSpace(req.S3.Bucket)
		if bucket == "" {
			return nil, fmt.Errorf("%w: s3 bucket must not be empty when s3 output is configured", ErrInvalidEgressRequest)
		}
		fileOutput.Output = &lkproto.EncodedFileOutput_S3{
			S3: &lkproto.S3Upload{
				AccessKey:      req.S3.AccessKey,
				Secret:         req.S3.Secret,
				Region:         strings.TrimSpace(req.S3.Region),
				Endpoint:       strings.TrimSpace(req.S3.Endpoint),
				Bucket:         bucket,
				ForcePathStyle: req.S3.ForcePathStyle,
			},
		}
	}

	rpcReq := &lkproto.RoomCompositeEgressRequest{
		RoomName:  roomName,
		Layout:    strings.TrimSpace(req.Layout),
		AudioOnly: req.AudioOnly,
		Output: &lkproto.RoomCompositeEgressRequest_File{
			File: fileOutput,
		},
	}

	grant := &auth.VideoGrant{RoomRecord: true}
	var snap EgressSnapshot
	err = m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		info, callErr := m.egressClient.StartRoomCompositeEgress(callCtx, rpcReq)
		if callErr != nil {
			return callErr
		}
		snap = egressSnapshotFromProto(info)
		return nil
	})
	if err != nil {
		return nil, err
	}
	return &snap, nil
}

// StopEgress stops an active LiveKit Egress job via Egress.StopEgress.
func (m *TwirpRoomManager) StopEgress(ctx context.Context, egressID string) (*EgressSnapshot, error) {
	egressID = strings.TrimSpace(egressID)
	if egressID == "" {
		return nil, fmt.Errorf("%w: egress ID must not be empty", ErrInvalidEgressRequest)
	}

	grant := &auth.VideoGrant{RoomRecord: true}
	var snap EgressSnapshot
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		info, callErr := m.egressClient.StopEgress(callCtx, &lkproto.StopEgressRequest{
			EgressId: egressID,
		})
		if callErr != nil {
			if isTwirpCode(callErr, twirp.NotFound) {
				return fmt.Errorf("%w: %w", ErrEgressNotFound, callErr)
			}
			return callErr
		}
		snap = egressSnapshotFromProto(info)
		return nil
	})
	if err != nil {
		return nil, err
	}
	return &snap, nil
}

// ListEgress lists LiveKit Egress jobs, optionally filtered by room name and active status.
func (m *TwirpRoomManager) ListEgress(ctx context.Context, roomName string, activeOnly bool) ([]EgressSnapshot, error) {
	grant := &auth.VideoGrant{RoomRecord: true}
	items := []EgressSnapshot{}
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		resp, callErr := m.egressClient.ListEgress(callCtx, &lkproto.ListEgressRequest{
			RoomName: strings.TrimSpace(roomName),
			Active:   activeOnly,
		})
		if callErr != nil {
			return callErr
		}
		raw := resp.GetItems()
		items = make([]EgressSnapshot, 0, len(raw))
		for _, info := range raw {
			if info == nil {
				continue
			}
			items = append(items, egressSnapshotFromProto(info))
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return items, nil
}

func parseEncodedFileType(raw string) (lkproto.EncodedFileType, error) {
	switch strings.ToUpper(strings.TrimSpace(raw)) {
	case "", "DEFAULT", "DEFAULT_FILETYPE":
		return lkproto.EncodedFileType_DEFAULT_FILETYPE, nil
	case "MP4":
		return lkproto.EncodedFileType_MP4, nil
	case "OGG":
		return lkproto.EncodedFileType_OGG, nil
	case "MP3":
		return lkproto.EncodedFileType_MP3, nil
	default:
		return lkproto.EncodedFileType_DEFAULT_FILETYPE, fmt.Errorf("%w: unsupported file_type %q", ErrInvalidEgressRequest, raw)
	}
}

func egressSnapshotFromProto(info *lkproto.EgressInfo) EgressSnapshot {
	if info == nil {
		return EgressSnapshot{}
	}
	return EgressSnapshot{
		EgressID:  info.GetEgressId(),
		RoomName:  info.GetRoomName(),
		Status:    info.GetStatus().String(),
		Error:     info.GetError(),
		StartedAt: unixNanoToTime(info.GetStartedAt()),
		EndedAt:   unixNanoToTime(info.GetEndedAt()),
		UpdatedAt: unixNanoToTime(info.GetUpdatedAt()),
	}
}

func unixNanoToTime(ns int64) time.Time {
	if ns <= 0 {
		return time.Time{}
	}
	return time.Unix(0, ns).UTC()
}
