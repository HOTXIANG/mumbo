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

func TestTwirpRoomManagerListDispatchUncreatedRoomAndErrors(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	cases := []struct {
		name         string
		handler      func(w http.ResponseWriter)
		wantEmpty    bool
		wantErr      bool
		wantAttempts int32
	}{
		{
			name: "twirp NotFound returns empty without retry",
			handler: func(w http.ResponseWriter) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(twirp.NotFound))
				_, _ = w.Write([]byte(`{"code":"not_found","msg":"room not found"}`))
			},
			wantEmpty:    true,
			wantAttempts: 1,
		},
		{
			name: "livekit v1.14.1 unavailable no response from servers returns empty without retry",
			handler: func(w http.ResponseWriter) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(twirp.Unavailable))
				_, _ = w.Write([]byte(`{"code":"unavailable","msg":"no response from servers"}`))
			},
			wantEmpty:    true,
			wantAttempts: 1,
		},
		{
			name: "livekit unavailable signature tolerates case and whitespace",
			handler: func(w http.ResponseWriter) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(twirp.Unavailable))
				_, _ = w.Write([]byte(`{"code":"unavailable","msg":"  No response from servers  "}`))
			},
			wantEmpty:    true,
			wantAttempts: 1,
		},
		{
			name: "generic twirp unavailable retries and returns error",
			handler: func(w http.ResponseWriter) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(twirp.Unavailable))
				_, _ = w.Write([]byte(`{"code":"unavailable","msg":"service unavailable"}`))
			},
			wantErr:      true,
			wantAttempts: 3,
		},
		{
			name: "unavailable with extended msg does not match uncreated room signature",
			handler: func(w http.ResponseWriter) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(twirp.Unavailable))
				_, _ = w.Write([]byte(`{"code":"unavailable","msg":"no response from servers after timeout"}`))
			},
			wantErr:      true,
			wantAttempts: 3,
		},
		{
			name: "non-unavailable twirp code with matching msg still errors",
			handler: func(w http.ResponseWriter) {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(twirp.Internal))
				_, _ = w.Write([]byte(`{"code":"internal","msg":"no response from servers"}`))
			},
			wantErr:      true,
			wantAttempts: 3,
		},
		{
			name: "intermediary plain 503 retries and returns error",
			handler: func(w http.ResponseWriter) {
				w.Header().Set("Content-Type", "text/plain")
				w.WriteHeader(http.StatusServiceUnavailable)
				_, _ = w.Write([]byte("Service Unavailable"))
			},
			wantErr:      true,
			wantAttempts: 3,
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			var attempts atomic.Int32
			srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
				if r.URL.Path != "/twirp/livekit.AgentDispatchService/ListDispatch" {
					t.Fatalf("unexpected path: %s", r.URL.Path)
				}
				attempts.Add(1)
				tc.handler(w)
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

			got, err := mgr.ListDispatch(context.Background(), "mumbo-idle")
			if tc.wantErr {
				if err == nil {
					t.Fatalf("expected error, got nil (dispatches=%+v)", got)
				}
			} else if err != nil {
				t.Fatalf("unexpected error: %v", err)
			}
			if tc.wantEmpty {
				if got == nil || len(got) != 0 {
					t.Fatalf("expected non-nil empty slice, got %#v", got)
				}
			}
			if attempts.Load() != tc.wantAttempts {
				t.Fatalf("expected %d attempt(s), got %d", tc.wantAttempts, attempts.Load())
			}
		})
	}

	t.Run("transport connection refused returns error", func(t *testing.T) {
		srv := httptest.NewServer(http.HandlerFunc(func(http.ResponseWriter, *http.Request) {}))
		addr := srv.URL
		srv.Close()

		mgr, err := NewTwirpRoomManager(
			"ws://"+strings.TrimPrefix(addr, "http://"),
			apiKey,
			apiSecret,
			WithMaxAttempts(2),
			WithRetryBaseDelay(time.Millisecond),
		)
		if err != nil {
			t.Fatalf("NewTwirpRoomManager: %v", err)
		}

		if _, err := mgr.ListDispatch(context.Background(), "mumbo-idle"); err == nil {
			t.Fatal("expected transport error for closed server, got nil")
		}
	})

	t.Run("context deadline exceeded returns error", func(t *testing.T) {
		release := make(chan struct{})
		srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
			select {
			case <-r.Context().Done():
			case <-release:
			}
		}))
		defer srv.Close()
		defer close(release)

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

		ctx, cancel := context.WithTimeout(context.Background(), 20*time.Millisecond)
		defer cancel()
		if _, err := mgr.ListDispatch(ctx, "mumbo-idle"); !errors.Is(err, context.DeadlineExceeded) {
			t.Fatalf("expected context.DeadlineExceeded, got %v", err)
		}
	})
}
