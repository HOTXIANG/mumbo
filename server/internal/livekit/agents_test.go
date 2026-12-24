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

func TestTwirpRoomManagerAgentDispatchLifecycleAndRetry(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	var createAttempts atomic.Int32

	verifyAuth := func(t *testing.T, r *http.Request, wantRoom string) {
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
		if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room != wantRoom {
			t.Fatalf("expected RoomAdmin grant for room %q, got %+v", wantRoom, claims.Video)
		}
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
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(code))
		_, _ = w.Write([]byte(`{"code":"` + string(code) + `","msg":"` + msg + `"}`))
	}

	nowNano := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC).UnixNano()

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)

		switch r.URL.Path {
		case "/twirp/livekit.AgentDispatchService/CreateDispatch":
			var req lkproto.CreateAgentDispatchRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal CreateAgentDispatchRequest: %v", err)
			}
			verifyAuth(t, r, req.GetRoom())
			if createAttempts.Add(1) == 1 {
				writeTwirpError(w, twirp.Unavailable, "transient failure")
				return
			}
			writeProto(w, &lkproto.AgentDispatch{
				Id:         "AD_123",
				AgentName:  req.GetAgentName(),
				Room:       req.GetRoom(),
				Metadata:   req.GetMetadata(),
				Attributes: req.GetAttributes(),
				State:      &lkproto.AgentDispatchState{CreatedAt: nowNano},
			})

		case "/twirp/livekit.AgentDispatchService/ListDispatch":
			var req lkproto.ListAgentDispatchRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal ListAgentDispatchRequest: %v", err)
			}
			verifyAuth(t, r, req.GetRoom())
			if req.GetRoom() == "mumbo-empty" {
				writeTwirpError(w, twirp.NotFound, "room not found")
				return
			}
			writeProto(w, &lkproto.ListAgentDispatchResponse{
				AgentDispatches: []*lkproto.AgentDispatch{
					{
						Id:        "AD_123",
						AgentName: "voice-bot",
						Room:      req.GetRoom(),
						State:     &lkproto.AgentDispatchState{CreatedAt: nowNano},
					},
				},
			})

		case "/twirp/livekit.AgentDispatchService/DeleteDispatch":
			var req lkproto.DeleteAgentDispatchRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal DeleteAgentDispatchRequest: %v", err)
			}
			verifyAuth(t, r, req.GetRoom())
			if req.GetDispatchId() == "AD_missing" {
				writeTwirpError(w, twirp.NotFound, "dispatch not found")
				return
			}
			writeProto(w, &lkproto.AgentDispatch{Id: req.GetDispatchId(), Room: req.GetRoom()})

		default:
			t.Fatalf("unexpected Twirp path: %s", r.URL.Path)
		}
	}))
	defer srv.Close()

	mgr, err := NewTwirpRoomManager(
		"ws://"+strings.TrimPrefix(srv.URL, "http://"),
		apiKey,
		apiSecret,
		WithMaxAttempts(3),
		WithRetryBaseDelay(time.Millisecond),
	)
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	ctx := context.Background()

	// CreateDispatch retries on transient Unavailable and returns snapshot.
	snap, err := mgr.CreateDispatch(ctx, AgentDispatchRequest{
		RoomName:   "mumbo-root",
		AgentName:  "voice-bot",
		Metadata:   `{"lang":"zh"}`,
		Attributes: map[string]string{"role": "assistant"},
	})
	if err != nil {
		t.Fatalf("CreateDispatch: %v", err)
	}
	if createAttempts.Load() != 2 {
		t.Fatalf("expected 2 attempts, got %d", createAttempts.Load())
	}
	if snap.ID != "AD_123" || snap.AgentName != "voice-bot" || snap.RoomName != "mumbo-root" {
		t.Fatalf("unexpected snapshot: %+v", snap)
	}
	if snap.CreatedAt == nil || snap.CreatedAt.UnixNano() != nowNano {
		t.Fatalf("unexpected created_at: %+v", snap.CreatedAt)
	}

	// ListDispatch returns snapshots and maps missing room to empty slice.
	list, err := mgr.ListDispatch(ctx, "mumbo-root")
	if err != nil {
		t.Fatalf("ListDispatch: %v", err)
	}
	if len(list) != 1 || list[0].ID != "AD_123" {
		t.Fatalf("unexpected dispatches: %+v", list)
	}
	empty, err := mgr.ListDispatch(ctx, "mumbo-empty")
	if err != nil {
		t.Fatalf("ListDispatch empty: %v", err)
	}
	if len(empty) != 0 {
		t.Fatalf("expected empty slice, got %+v", empty)
	}

	// DeleteDispatch succeeds and maps NotFound to ErrAgentDispatchNotFound.
	if err := mgr.DeleteDispatch(ctx, "mumbo-root", "AD_123"); err != nil {
		t.Fatalf("DeleteDispatch: %v", err)
	}
	if err := mgr.DeleteDispatch(ctx, "mumbo-root", "AD_missing"); !errors.Is(err, ErrAgentDispatchNotFound) {
		t.Fatalf("expected ErrAgentDispatchNotFound, got %v", err)
	}

	// Validation fails fast without hitting server.
	if _, err := mgr.CreateDispatch(ctx, AgentDispatchRequest{RoomName: "mumbo-root"}); !errors.Is(err, ErrInvalidAgentDispatchRequest) {
		t.Fatalf("expected ErrInvalidAgentDispatchRequest, got %v", err)
	}
	if _, err := mgr.CreateDispatch(ctx, AgentDispatchRequest{
		RoomName:   "mumbo-root",
		AgentName:  "voice-bot",
		Attributes: map[string]string{"lk.reserved": "bad"},
	}); !errors.Is(err, ErrInvalidAttributes) {
		t.Fatalf("expected ErrInvalidAttributes, got %v", err)
	}
	if _, err := mgr.ListDispatch(ctx, ""); !errors.Is(err, ErrInvalidAgentDispatchRequest) {
		t.Fatalf("expected ErrInvalidAgentDispatchRequest on empty room, got %v", err)
	}
	if err := mgr.DeleteDispatch(ctx, "mumbo-root", ""); !errors.Is(err, ErrInvalidAgentDispatchRequest) {
		t.Fatalf("expected ErrInvalidAgentDispatchRequest on empty id, got %v", err)
	}
}

func TestTwirpRoomManagerListDispatchUncreatedRoomUnavailable(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	var uncreatedAttempts, outageAttempts atomic.Int32

	writeTwirpError := func(w http.ResponseWriter, code twirp.ErrorCode, msg string) {
		w.Header().Set("Content-Type", "application/json")
		w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(code))
		_, _ = w.Write([]byte(`{"code":"` + string(code) + `","msg":"` + msg + `"}`))
	}

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		if r.URL.Path != "/twirp/livekit.AgentDispatchService/ListDispatch" {
			t.Fatalf("unexpected Twirp path: %s", r.URL.Path)
		}
		var req lkproto.ListAgentDispatchRequest
		if err := proto.Unmarshal(body, &req); err != nil {
			t.Fatalf("unmarshal ListAgentDispatchRequest: %v", err)
		}
		switch req.GetRoom() {
		case "mumbo-uncreated":
			// LiveKit v1.14.1 response for a room that has not been allocated yet.
			uncreatedAttempts.Add(1)
			writeTwirpError(w, twirp.Unavailable, "no response from servers")
		case "mumbo-outage":
			// Genuine unavailable error without the uncreated-room signature.
			outageAttempts.Add(1)
			writeTwirpError(w, twirp.Unavailable, "temporary outage")
		default:
			t.Fatalf("unexpected room: %q", req.GetRoom())
		}
	}))
	defer srv.Close()

	mgr, err := NewTwirpRoomManager(
		"ws://"+strings.TrimPrefix(srv.URL, "http://"),
		apiKey,
		apiSecret,
		WithMaxAttempts(3),
		WithRetryBaseDelay(time.Millisecond),
	)
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	ctx := context.Background()

	// Uncreated room: empty slice, no error, and no retry backoff (single attempt).
	list, err := mgr.ListDispatch(ctx, "mumbo-uncreated")
	if err != nil {
		t.Fatalf("ListDispatch uncreated room: %v", err)
	}
	if list == nil || len(list) != 0 {
		t.Fatalf("expected empty non-nil slice, got %#v", list)
	}
	if got := uncreatedAttempts.Load(); got != 1 {
		t.Fatalf("expected 1 attempt for uncreated room, got %d", got)
	}

	// Genuine unavailable error still retries up to max attempts and propagates.
	if _, err := mgr.ListDispatch(ctx, "mumbo-outage"); err == nil {
		t.Fatal("expected error for genuine unavailable response, got nil")
	} else if !isTwirpCode(err, twirp.Unavailable) {
		t.Fatalf("expected twirp Unavailable error, got %v", err)
	}
	if got := outageAttempts.Load(); got != 3 {
		t.Fatalf("expected 3 attempts for genuine outage, got %d", got)
	}
}
