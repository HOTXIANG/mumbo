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

var (
	// ErrInvalidIngressRequest is returned when an Ingress RPC request fails validation.
	ErrInvalidIngressRequest = errors.New("invalid ingress request")
	// ErrIngressNotFound is returned when the target Ingress endpoint does not exist.
	ErrIngressNotFound = errors.New("ingress not found")
)

// CreateIngressRequest configures a new LiveKit Ingress endpoint.
type CreateIngressRequest struct {
	InputType           string
	Name                string
	RoomName            string
	ParticipantIdentity string
	ParticipantName     string
	ParticipantMetadata string
	URL                 string
	EnableTranscoding   *bool
	Enabled             *bool
}

// IngressSnapshot captures safe, non-secret metadata for a LiveKit Ingress endpoint.
// Stream keys are intentionally omitted from serialized output.
type IngressSnapshot struct {
	IngressID           string `json:"ingress_id"`
	Name                string `json:"name"`
	InputType           string `json:"input_type"`
	URL                 string `json:"url,omitempty"`
	RoomName            string `json:"room_name"`
	ParticipantIdentity string `json:"participant_identity"`
	ParticipantName     string `json:"participant_name,omitempty"`
	Reusable            bool   `json:"reusable"`
	Enabled             bool   `json:"enabled"`
	HasStreamKey        bool   `json:"has_stream_key"`
	Status              string `json:"status,omitempty"`
	Error               string `json:"error,omitempty"`
}

// IngressManager manages LiveKit Ingress endpoints via Twirp RPCs.
type IngressManager interface {
	CreateIngress(ctx context.Context, req CreateIngressRequest) (*IngressSnapshot, error)
	ListIngress(ctx context.Context, roomName string) ([]IngressSnapshot, error)
	DeleteIngress(ctx context.Context, ingressID string) (*IngressSnapshot, error)
}

var _ IngressManager = (*TwirpRoomManager)(nil)

// CreateIngress creates a LiveKit Ingress endpoint via Ingress.CreateIngress.
func (m *TwirpRoomManager) CreateIngress(ctx context.Context, req CreateIngressRequest) (*IngressSnapshot, error) {
	inputType, err := parseIngressInput(req.InputType)
	if err != nil {
		return nil, err
	}
	roomName := strings.TrimSpace(req.RoomName)
	if roomName == "" {
		return nil, fmt.Errorf("%w: room name must not be empty", ErrInvalidIngressRequest)
	}
	identity := strings.TrimSpace(req.ParticipantIdentity)
	if identity == "" {
		return nil, fmt.Errorf("%w: participant identity must not be empty", ErrInvalidIngressRequest)
	}
	if err := ValidateMetadata(req.ParticipantMetadata); err != nil {
		return nil, fmt.Errorf("%w: %w", ErrInvalidIngressRequest, err)
	}
	sourceURL := strings.TrimSpace(req.URL)
	if inputType == lkproto.IngressInput_URL_INPUT && sourceURL == "" {
		return nil, fmt.Errorf("%w: url is required for URL_INPUT", ErrInvalidIngressRequest)
	}

	rpcReq := &lkproto.CreateIngressRequest{
		InputType:           inputType,
		Name:                strings.TrimSpace(req.Name),
		RoomName:            roomName,
		ParticipantIdentity: identity,
		ParticipantName:     strings.TrimSpace(req.ParticipantName),
		ParticipantMetadata: req.ParticipantMetadata,
		Url:                 sourceURL,
		EnableTranscoding:   req.EnableTranscoding,
		Enabled:             req.Enabled,
	}

	grant := &auth.VideoGrant{IngressAdmin: true}
	var snap IngressSnapshot
	err = m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		info, callErr := m.ingressClient.CreateIngress(callCtx, rpcReq)
		if callErr != nil {
			return callErr
		}
		snap = ingressSnapshotFromProto(info)
		return nil
	})
	if err != nil {
		return nil, err
	}
	return &snap, nil
}

// ListIngress lists LiveKit Ingress endpoints, optionally filtered by room name.
func (m *TwirpRoomManager) ListIngress(ctx context.Context, roomName string) ([]IngressSnapshot, error) {
	grant := &auth.VideoGrant{IngressAdmin: true}
	items := []IngressSnapshot{}
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		resp, callErr := m.ingressClient.ListIngress(callCtx, &lkproto.ListIngressRequest{
			RoomName: strings.TrimSpace(roomName),
		})
		if callErr != nil {
			return callErr
		}
		raw := resp.GetItems()
		items = make([]IngressSnapshot, 0, len(raw))
		for _, info := range raw {
			if info == nil {
				continue
			}
			items = append(items, ingressSnapshotFromProto(info))
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return items, nil
}

// DeleteIngress deletes a LiveKit Ingress endpoint via Ingress.DeleteIngress.
func (m *TwirpRoomManager) DeleteIngress(ctx context.Context, ingressID string) (*IngressSnapshot, error) {
	ingressID = strings.TrimSpace(ingressID)
	if ingressID == "" {
		return nil, fmt.Errorf("%w: ingress ID must not be empty", ErrInvalidIngressRequest)
	}

	grant := &auth.VideoGrant{IngressAdmin: true}
	var snap IngressSnapshot
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		info, callErr := m.ingressClient.DeleteIngress(callCtx, &lkproto.DeleteIngressRequest{
			IngressId: ingressID,
		})
		if callErr != nil {
			if isTwirpCode(callErr, twirp.NotFound) {
				return fmt.Errorf("%w: %w", ErrIngressNotFound, callErr)
			}
			return callErr
		}
		snap = ingressSnapshotFromProto(info)
		return nil
	})
	if err != nil {
		return nil, err
	}
	return &snap, nil
}

func parseIngressInput(raw string) (lkproto.IngressInput, error) {
	switch strings.ToUpper(strings.TrimSpace(raw)) {
	case "", "RTMP", "RTMP_INPUT":
		return lkproto.IngressInput_RTMP_INPUT, nil
	case "WHIP", "WHIP_INPUT":
		return lkproto.IngressInput_WHIP_INPUT, nil
	case "URL", "URL_INPUT":
		return lkproto.IngressInput_URL_INPUT, nil
	default:
		return lkproto.IngressInput_RTMP_INPUT, fmt.Errorf("%w: unsupported input_type %q", ErrInvalidIngressRequest, raw)
	}
}

func ingressSnapshotFromProto(info *lkproto.IngressInfo) IngressSnapshot {
	if info == nil {
		return IngressSnapshot{}
	}
	enabled := true
	if info.Enabled != nil {
		enabled = info.GetEnabled()
	}
	status := ""
	errMsg := ""
	if st := info.GetState(); st != nil {
		status = st.GetStatus().String()
		errMsg = st.GetError()
	}
	return IngressSnapshot{
		IngressID:           info.GetIngressId(),
		Name:                info.GetName(),
		InputType:           info.GetInputType().String(),
		URL:                 info.GetUrl(),
		RoomName:            info.GetRoomName(),
		ParticipantIdentity: info.GetParticipantIdentity(),
		ParticipantName:     info.GetParticipantName(),
		Reusable:            info.GetReusable(),
		Enabled:             enabled,
		HasStreamKey:        strings.TrimSpace(info.GetStreamKey()) != "",
		Status:              status,
		Error:               errMsg,
	}
}
