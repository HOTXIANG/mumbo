package livekit

import (
	"context"
	"errors"
	"strings"
	"time"
	"unicode/utf8"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
)

const (
	// MaxAgentNameLength is the maximum rune length of a dispatched agent worker name.
	MaxAgentNameLength = 128
	// MaxDispatchIDLength is the maximum rune length of a LiveKit agent dispatch ID.
	MaxDispatchIDLength = 128
)

var (
	// ErrAgentDispatchNotFound indicates the requested agent dispatch does not exist.
	ErrAgentDispatchNotFound = errors.New("agent dispatch not found")
	// ErrInvalidAgentDispatchRequest indicates invalid agent dispatch parameters.
	ErrInvalidAgentDispatchRequest = errors.New("invalid agent dispatch request")
)

// AgentDispatchRequest describes parameters for dispatching an external LiveKit Agent worker.
type AgentDispatchRequest struct {
	RoomName   string
	AgentName  string
	Metadata   string
	Attributes map[string]string
}

// AgentDispatchSnapshot captures minimal metadata for a LiveKit AgentDispatch record.
type AgentDispatchSnapshot struct {
	ID         string            `json:"id"`
	AgentName  string            `json:"agent_name"`
	RoomName   string            `json:"room_name"`
	Metadata   string            `json:"metadata,omitempty"`
	Attributes map[string]string `json:"attributes,omitempty"`
	CreatedAt  *time.Time        `json:"created_at,omitempty"`
	DeletedAt  *time.Time        `json:"deleted_at,omitempty"`
}

// AgentDispatcher manages explicit LiveKit Agent worker dispatches via AgentDispatchService.
type AgentDispatcher interface {
	CreateDispatch(ctx context.Context, req AgentDispatchRequest) (*AgentDispatchSnapshot, error)
	ListDispatch(ctx context.Context, roomName string) ([]AgentDispatchSnapshot, error)
	DeleteDispatch(ctx context.Context, roomName, dispatchID string) error
}

var _ AgentDispatcher = (*TwirpRoomManager)(nil)

// CreateDispatch explicitly dispatches an external Agent worker to a LiveKit room.
func (m *TwirpRoomManager) CreateDispatch(ctx context.Context, req AgentDispatchRequest) (*AgentDispatchSnapshot, error) {
	roomName := strings.TrimSpace(req.RoomName)
	agentName := strings.TrimSpace(req.AgentName)
	if roomName == "" || agentName == "" {
		return nil, ErrInvalidAgentDispatchRequest
	}
	if utf8.RuneCountInString(agentName) > MaxAgentNameLength {
		return nil, ErrInvalidAgentDispatchRequest
	}
	if err := ValidateMetadata(req.Metadata); err != nil {
		return nil, err
	}
	attrs, err := ValidateAttributes(req.Attributes)
	if err != nil {
		return nil, err
	}

	var snapshot *AgentDispatchSnapshot
	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	err = m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		resp, err := m.agents.CreateDispatch(callCtx, &lkproto.CreateAgentDispatchRequest{
			Room:       roomName,
			AgentName:  agentName,
			Metadata:   req.Metadata,
			Attributes: attrs,
		})
		if err != nil {
			return err
		}
		snapshot = agentDispatchSnapshotFromProto(resp)
		return nil
	})
	if err != nil {
		return nil, err
	}
	return snapshot, nil
}

// uncreatedRoomUnavailableMsg is the message LiveKit v1.14.1 returns with
// twirp.Unavailable when AgentDispatchService.ListDispatch is called for a room
// that has not been allocated yet.
const uncreatedRoomUnavailableMsg = "no response from servers"

// isUncreatedRoomUnavailable reports whether err is the LiveKit v1.14.1 response
// for a room that has not been created yet: twirp.Unavailable with the exact
// "no response from servers" message. Any other unavailable or transport error
// is not matched so that genuine SFU outages still retry and propagate.
func isUncreatedRoomUnavailable(err error) bool {
	var twErr twirp.Error
	if !errors.As(err, &twErr) {
		return false
	}
	return twErr.Code() == twirp.Unavailable && twErr.Msg() == uncreatedRoomUnavailableMsg
}

// ListDispatch returns all agent dispatches associated with a LiveKit room.
// A missing room is returned as an empty slice without error, including the
// LiveKit v1.14.1 uncreated-room response (twirp.Unavailable "no response from servers").
func (m *TwirpRoomManager) ListDispatch(ctx context.Context, roomName string) ([]AgentDispatchSnapshot, error) {
	roomName = strings.TrimSpace(roomName)
	if roomName == "" {
		return nil, ErrInvalidAgentDispatchRequest
	}

	snapshots := []AgentDispatchSnapshot{}
	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		resp, err := m.agents.ListDispatch(callCtx, &lkproto.ListAgentDispatchRequest{
			Room: roomName,
		})
		if err != nil {
			if isTwirpCode(err, twirp.NotFound) || isUncreatedRoomUnavailable(err) {
				snapshots = []AgentDispatchSnapshot{}
				return nil
			}
			return err
		}
		items := resp.GetAgentDispatches()
		snapshots = make([]AgentDispatchSnapshot, 0, len(items))
		for _, d := range items {
			if d == nil {
				continue
			}
			snapshots = append(snapshots, *agentDispatchSnapshotFromProto(d))
		}
		return nil
	})
	if err != nil {
		return nil, err
	}
	return snapshots, nil
}

// DeleteDispatch cancels and deletes an explicit agent dispatch from a LiveKit room.
func (m *TwirpRoomManager) DeleteDispatch(ctx context.Context, roomName, dispatchID string) error {
	roomName = strings.TrimSpace(roomName)
	dispatchID = strings.TrimSpace(dispatchID)
	if roomName == "" || dispatchID == "" {
		return ErrInvalidAgentDispatchRequest
	}
	if utf8.RuneCountInString(dispatchID) > MaxDispatchIDLength {
		return ErrInvalidAgentDispatchRequest
	}

	grant := &auth.VideoGrant{
		RoomAdmin: true,
		Room:      roomName,
	}
	err := m.doWithRetry(ctx, grant, func(callCtx context.Context) error {
		_, err := m.agents.DeleteDispatch(callCtx, &lkproto.DeleteAgentDispatchRequest{
			Room:       roomName,
			DispatchId: dispatchID,
		})
		return err
	})
	if isTwirpCode(err, twirp.NotFound) {
		return ErrAgentDispatchNotFound
	}
	return err
}

func agentDispatchSnapshotFromProto(d *lkproto.AgentDispatch) *AgentDispatchSnapshot {
	if d == nil {
		return nil
	}
	snap := &AgentDispatchSnapshot{
		ID:         d.GetId(),
		AgentName:  d.GetAgentName(),
		RoomName:   d.GetRoom(),
		Metadata:   d.GetMetadata(),
		Attributes: cloneStringMap(d.GetAttributes()),
	}
	if st := d.GetState(); st != nil {
		if ts := dispatchTimestamp(st.GetCreatedAt()); ts != nil {
			snap.CreatedAt = ts
		}
		if ts := dispatchTimestamp(st.GetDeletedAt()); ts != nil {
			snap.DeletedAt = ts
		}
	}
	return snap
}

func dispatchTimestamp(raw int64) *time.Time {
	if raw <= 0 {
		return nil
	}
	var t time.Time
	switch {
	case raw >= 1_000_000_000_000_000: // nanoseconds
		t = time.Unix(0, raw).UTC()
	case raw >= 1_000_000_000_000: // milliseconds
		t = time.UnixMilli(raw).UTC()
	default: // seconds
		t = time.Unix(raw, 0).UTC()
	}
	return &t
}

func cloneStringMap(in map[string]string) map[string]string {
	if len(in) == 0 {
		return nil
	}
	out := make(map[string]string, len(in))
	for k, v := range in {
		out[k] = v
	}
	return out
}
