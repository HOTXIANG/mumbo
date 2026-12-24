package livekit

import (
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
	"google.golang.org/protobuf/proto"
)

func TestTwirpRoomManagerModerationRPCs(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	var (
		gotRemove      atomic.Bool
		gotMute        atomic.Bool
		gotGetPart     atomic.Bool
		gotUpdatePart  atomic.Bool
		gotMove        atomic.Bool
		gotUnimplMove  atomic.Bool
		gotUpdatedPerm *lkproto.ParticipantPermission
	)

	verifyBearer := func(t *testing.T, r *http.Request) *auth.ClaimGrants {
		t.Helper()
		hdr := r.Header.Get("Authorization")
		if !strings.HasPrefix(hdr, "Bearer ") {
			t.Fatalf("expected Bearer auth header on %s, got %q", r.URL.Path, hdr)
		}
		verifier, err := auth.ParseAPIToken(strings.TrimPrefix(hdr, "Bearer "))
		if err != nil {
			t.Fatalf("ParseAPIToken: %v", err)
		}
		_, claims, err := verifier.Verify(apiSecret)
		if err != nil {
			t.Fatalf("Verify: %v", err)
		}
		return claims
	}

	writeProto := func(w http.ResponseWriter, msg proto.Message) {
		raw, err := proto.Marshal(msg)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/protobuf")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(raw)
	}

	writeTwirpError := func(w http.ResponseWriter, code twirp.ErrorCode, msg string) {
		status := twirp.ServerHTTPStatusFromErrorCode(code)
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(status)
		_, _ = w.Write([]byte(`{"code":"` + string(code) + `","msg":"` + msg + `"}`))
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		claims := verifyBearer(t, r)
		body, _ := io.ReadAll(r.Body)

		switch r.URL.Path {
		case "/twirp/livekit.RoomService/RemoveParticipant":
			if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room == "" {
				t.Fatalf("RemoveParticipant missing roomAdmin/room grant: %+v", claims.Video)
			}
			var req lkproto.RoomParticipantIdentity
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal RoomParticipantIdentity: %v", err)
			}
			switch req.Identity {
			case "missing":
				writeTwirpError(w, twirp.NotFound, "participant not found")
			case "sfu-err":
				writeTwirpError(w, twirp.Unavailable, "sfu down")
			default:
				gotRemove.Store(true)
				writeProto(w, &lkproto.RemoveParticipantResponse{})
			}

		case "/twirp/livekit.RoomService/MutePublishedTrack":
			if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room == "" {
				t.Fatalf("MutePublishedTrack missing roomAdmin/room grant: %+v", claims.Video)
			}
			var req lkproto.MuteRoomTrackRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal MuteRoomTrackRequest: %v", err)
			}
			switch req.Identity {
			case "missing":
				writeTwirpError(w, twirp.NotFound, "participant not found")
			case "sfu-err":
				writeTwirpError(w, twirp.Internal, "mute failure")
			default:
				if req.TrackSid != "TR_123" || !req.Muted {
					t.Fatalf("unexpected mute request: %+v", &req)
				}
				gotMute.Store(true)
				writeProto(w, &lkproto.MuteRoomTrackResponse{
					Track: &lkproto.TrackInfo{Sid: req.TrackSid, Type: lkproto.TrackType_AUDIO, Muted: req.Muted},
				})
			}

		case "/twirp/livekit.RoomService/GetParticipant":
			if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room == "" {
				t.Fatalf("GetParticipant missing roomAdmin/room grant: %+v", claims.Video)
			}
			var req lkproto.RoomParticipantIdentity
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal GetParticipant: %v", err)
			}
			if req.Identity == "missing" {
				writeTwirpError(w, twirp.NotFound, "participant not found")
				return
			}
			gotGetPart.Store(true)
			writeProto(w, &lkproto.ParticipantInfo{
				Identity: req.Identity,
				Name:     "Alice",
				Permission: &lkproto.ParticipantPermission{
					CanSubscribe:      true,
					CanPublish:        true,
					CanPublishData:    false,
					CanPublishSources: []lkproto.TrackSource{lkproto.TrackSource_MICROPHONE},
					CanUpdateMetadata: true,
				},
			})

		case "/twirp/livekit.RoomService/UpdateParticipant":
			if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room == "" {
				t.Fatalf("UpdateParticipant missing roomAdmin/room grant: %+v", claims.Video)
			}
			var req lkproto.UpdateParticipantRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal UpdateParticipantRequest: %v", err)
			}
			if req.Identity == "sfu-err" {
				writeTwirpError(w, twirp.Internal, "update failed")
				return
			}
			gotUpdatePart.Store(true)
			gotUpdatedPerm = req.GetPermission()
			writeProto(w, &lkproto.ParticipantInfo{
				Identity:   req.Identity,
				Name:       "Alice",
				Permission: req.Permission,
				Tracks: []*lkproto.TrackInfo{
					{Sid: "TR_123", Type: lkproto.TrackType_AUDIO, Muted: true},
				},
			})

		case "/twirp/livekit.RoomService/MoveParticipant":
			if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room == "" || claims.Video.DestinationRoom == "" {
				t.Fatalf("MoveParticipant missing required grants: %+v", claims.Video)
			}
			var req lkproto.MoveParticipantRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal MoveParticipantRequest: %v", err)
			}
			switch req.Identity {
			case "missing":
				writeTwirpError(w, twirp.NotFound, "participant not found")
			case "unimpl":
				gotUnimplMove.Store(true)
				writeTwirpError(w, twirp.Unimplemented, "cloud only")
			case "sfu-err":
				writeTwirpError(w, twirp.Unavailable, "sfu down")
			default:
				if req.DestinationRoom != "mumbo-dest" {
					t.Fatalf("unexpected destination room: %q", req.DestinationRoom)
				}
				gotMove.Store(true)
				writeProto(w, &lkproto.MoveParticipantResponse{})
			}

		default:
			t.Fatalf("unexpected Twirp path: %s", r.URL.Path)
		}
	}))
	defer srv.Close()

	mgr, err := NewTwirpRoomManager(
		srv.URL,
		apiKey,
		apiSecret,
		WithMaxAttempts(2),
		WithRetryBaseDelay(time.Millisecond),
	)
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	ctx := context.Background()

	// RemoveParticipant
	if err := mgr.RemoveParticipant(ctx, "mumbo-root", "alice"); err != nil {
		t.Fatalf("RemoveParticipant: %v", err)
	}
	if !gotRemove.Load() {
		t.Fatal("RemoveParticipant RPC was not invoked")
	}
	if err := mgr.RemoveParticipant(ctx, "mumbo-root", "missing"); !errors.Is(err, ErrParticipantNotFound) {
		t.Fatalf("expected ErrParticipantNotFound, got %v", err)
	}
	if err := mgr.RemoveParticipant(ctx, "mumbo-root", "sfu-err"); err == nil {
		t.Fatal("expected SFU error from RemoveParticipant")
	}

	// TakeoverParticipant treats missing participant as idempotent success.
	if err := mgr.TakeoverParticipant(ctx, "mumbo-root", "alice", time.Time{}); err != nil {
		t.Fatalf("TakeoverParticipant without revokeBefore: %v", err)
	}
	if err := mgr.TakeoverParticipant(ctx, "mumbo-root", "missing", time.Time{}); err != nil {
		t.Fatalf("TakeoverParticipant missing participant should be idempotent, got %v", err)
	}
	if err := mgr.TakeoverParticipant(ctx, "mumbo-root", "alice", time.Now().UTC()); err != nil {
		t.Fatalf("TakeoverParticipant with revokeBefore: %v", err)
	}
	if err := mgr.TakeoverParticipant(ctx, "mumbo-root", "sfu-err", time.Time{}); err == nil {
		t.Fatal("expected SFU error from TakeoverParticipant")
	}

	// MutePublishedTrack
	if err := mgr.MutePublishedTrack(ctx, "mumbo-root", "alice", "TR_123", true); err != nil {
		t.Fatalf("MutePublishedTrack: %v", err)
	}
	if !gotMute.Load() {
		t.Fatal("MutePublishedTrack RPC was not invoked")
	}
	if err := mgr.MutePublishedTrack(ctx, "mumbo-root", "missing", "TR_123", true); !errors.Is(err, ErrParticipantNotFound) {
		t.Fatalf("expected ErrParticipantNotFound from MutePublishedTrack, got %v", err)
	}
	if err := mgr.MutePublishedTrack(ctx, "mumbo-root", "sfu-err", "TR_123", true); err == nil {
		t.Fatal("expected SFU error from MutePublishedTrack")
	}

	// UpdateParticipant merges existing permissions
	canSub := false
	snap, err := mgr.UpdateParticipant(ctx, UpdateParticipantRequest{
		RoomName: "mumbo-root",
		Identity: "alice",
		Permission: &ParticipantPermissionUpdate{
			CanSubscribe: &canSub,
		},
	})
	if err != nil {
		t.Fatalf("UpdateParticipant: %v", err)
	}
	if !gotGetPart.Load() || !gotUpdatePart.Load() {
		t.Fatal("expected GetParticipant + UpdateParticipant to be invoked")
	}
	if gotUpdatedPerm == nil || gotUpdatedPerm.CanSubscribe || !gotUpdatedPerm.CanPublish || gotUpdatedPerm.CanPublishData || !gotUpdatedPerm.CanUpdateMetadata {
		t.Fatalf("permissions were not merged accurately: %+v", gotUpdatedPerm)
	}
	if len(gotUpdatedPerm.CanPublishSources) != 1 || gotUpdatedPerm.CanPublishSources[0] != lkproto.TrackSource_MICROPHONE {
		t.Fatalf("CanPublishSources was clobbered during partial update: %+v", gotUpdatedPerm.CanPublishSources)
	}
	if snap == nil || snap.CanSubscribe || !snap.CanPublish || len(snap.AudioTracks) != 1 || snap.AudioTracks[0].SID != "TR_123" {
		t.Fatalf("unexpected participant snapshot: %+v", snap)
	}
	if _, err := mgr.UpdateParticipant(ctx, UpdateParticipantRequest{
		RoomName:   "mumbo-root",
		Identity:   "missing",
		Permission: &ParticipantPermissionUpdate{CanSubscribe: &canSub},
	}); !errors.Is(err, ErrParticipantNotFound) {
		t.Fatalf("expected ErrParticipantNotFound from UpdateParticipant, got %v", err)
	}
	if _, err := mgr.UpdateParticipant(ctx, UpdateParticipantRequest{
		RoomName:   "mumbo-root",
		Identity:   "sfu-err",
		Permission: &ParticipantPermissionUpdate{CanSubscribe: &canSub},
	}); err == nil {
		t.Fatal("expected SFU error from UpdateParticipant")
	}

	// MoveParticipant
	if err := mgr.MoveParticipant(ctx, "mumbo-root", "alice", "mumbo-dest"); err != nil {
		t.Fatalf("MoveParticipant: %v", err)
	}
	if !gotMove.Load() {
		t.Fatal("MoveParticipant RPC was not invoked")
	}
	if err := mgr.MoveParticipant(ctx, "mumbo-root", "missing", "mumbo-dest"); !errors.Is(err, ErrParticipantNotFound) {
		t.Fatalf("expected ErrParticipantNotFound from MoveParticipant, got %v", err)
	}
	if err := mgr.MoveParticipant(ctx, "mumbo-root", "unimpl", "mumbo-dest"); !errors.Is(err, ErrUnsupportedRPC) {
		t.Fatalf("expected ErrUnsupportedRPC from MoveParticipant, got %v", err)
	}
	if !gotUnimplMove.Load() {
		t.Fatal("expected Unimplemented MoveParticipant call")
	}
	if err := mgr.MoveParticipant(ctx, "mumbo-root", "sfu-err", "mumbo-dest"); err == nil {
		t.Fatal("expected SFU error from MoveParticipant")
	}

	// Empty input guards
	if err := mgr.RemoveParticipant(ctx, "", "alice"); err == nil {
		t.Fatal("expected error for empty roomName")
	}
	if err := mgr.MutePublishedTrack(ctx, "r", "a", "", true); err == nil {
		t.Fatal("expected error for empty trackSID")
	}
	if err := mgr.MoveParticipant(ctx, "r", "a", ""); err == nil {
		t.Fatal("expected error for empty destinationRoom")
	}
}
