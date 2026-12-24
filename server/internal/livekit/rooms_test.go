package livekit

import (
	"context"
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

func TestNormalizeHTTPBaseURL(t *testing.T) {
	cases := []struct {
		in      string
		want    string
		wantErr bool
	}{
		{"ws://localhost:7880", "http://localhost:7880", false},
		{"wss://livekit.example.com/", "https://livekit.example.com", false},
		{"http://127.0.0.1:7880/prefix/", "http://127.0.0.1:7880/prefix", false},
		{"https://livekit.example.com?foo=bar#baz", "https://livekit.example.com", false},
		{"", "", true},
		{"ftp://example.com", "", true},
		{"ws://", "", true},
	}

	for _, tc := range cases {
		got, err := NormalizeHTTPBaseURL(tc.in)
		if tc.wantErr {
			if err == nil {
				t.Errorf("NormalizeHTTPBaseURL(%q): expected error, got %q", tc.in, got)
			}
			continue
		}
		if err != nil {
			t.Errorf("NormalizeHTTPBaseURL(%q): unexpected error: %v", tc.in, err)
			continue
		}
		if got != tc.want {
			t.Errorf("NormalizeHTTPBaseURL(%q): want %q, got %q", tc.in, tc.want, got)
		}
	}
}

func TestTwirpRoomManagerLifecycleAndAuth(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	var ensureAttempts atomic.Int32
	var listAttempts atomic.Int32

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
		if verifier.APIKey() != apiKey {
			t.Fatalf("unexpected api key %q", verifier.APIKey())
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
		case "/twirp/livekit.RoomService/CreateRoom":
			if claims.Video == nil || !claims.Video.RoomCreate {
				t.Fatalf("CreateRoom missing roomCreate grant: %+v", claims.Video)
			}
			var req lkproto.CreateRoomRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal CreateRoomRequest: %v", err)
			}
			attempt := ensureAttempts.Add(1)
			if attempt == 1 {
				// Simulate transient error to verify retry.
				writeTwirpError(w, twirp.Unavailable, "temporary outage")
				return
			}
			if req.Name == "mumbo-existing" {
				writeTwirpError(w, twirp.AlreadyExists, "room exists")
				return
			}
			if req.MaxParticipants != 12 {
				t.Fatalf("expected max_participants=12, got %d", req.MaxParticipants)
			}
			writeProto(w, &lkproto.Room{Name: req.Name, MaxParticipants: req.MaxParticipants})

		case "/twirp/livekit.RoomService/DeleteRoom":
			if claims.Video == nil || !claims.Video.RoomCreate {
				t.Fatalf("DeleteRoom missing roomCreate grant: %+v", claims.Video)
			}
			var req lkproto.DeleteRoomRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal DeleteRoomRequest: %v", err)
			}
			if req.Room == "mumbo-missing" {
				writeTwirpError(w, twirp.NotFound, "not found")
				return
			}
			writeProto(w, &lkproto.DeleteRoomResponse{})

		case "/twirp/livekit.RoomService/ListRooms":
			if claims.Video == nil || !claims.Video.RoomList {
				t.Fatalf("ListRooms missing roomList grant: %+v", claims.Video)
			}
			listAttempts.Add(1)
			writeProto(w, &lkproto.ListRoomsResponse{
				Rooms: []*lkproto.Room{
					{Name: "mumbo-root", NumParticipants: 2, MaxParticipants: 0},
				},
			})

		case "/twirp/livekit.RoomService/ListParticipants":
			if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room == "" {
				t.Fatalf("ListParticipants missing roomAdmin/room grant: %+v", claims.Video)
			}
			var req lkproto.ListParticipantsRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal ListParticipantsRequest: %v", err)
			}
			if req.Room == "mumbo-missing" {
				writeTwirpError(w, twirp.NotFound, "not found")
				return
			}
			writeProto(w, &lkproto.ListParticipantsResponse{
				Participants: []*lkproto.ParticipantInfo{
					{
						Identity:   "alice",
						Name:       "Alice",
						JoinedAtMs: 1766577600000,
						Tracks: []*lkproto.TrackInfo{
							{Type: lkproto.TrackType_AUDIO, Muted: true},
						},
					},
					{
						Identity: "bob",
						JoinedAt: 1766577605,
						Tracks: []*lkproto.TrackInfo{
							{Type: lkproto.TrackType_AUDIO, Muted: false},
						},
					},
				},
			})

		default:
			t.Fatalf("unexpected Twirp path: %s", r.URL.Path)
		}
	}))
	defer srv.Close()

	wsURL := "ws://" + strings.TrimPrefix(srv.URL, "http://")
	mgr, err := NewTwirpRoomManager(
		wsURL,
		apiKey,
		apiSecret,
		WithMaxAttempts(3),
		WithRetryBaseDelay(time.Millisecond),
	)
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}
	if mgr.BaseURL() != srv.URL {
		t.Fatalf("expected base URL %q, got %q", srv.URL, mgr.BaseURL())
	}

	ctx := context.Background()
	if err := mgr.EnsureRoom(ctx, "mumbo-lobby", 12); err != nil {
		t.Fatalf("EnsureRoom retryable: %v", err)
	}
	if ensureAttempts.Load() != 2 {
		t.Fatalf("expected 2 attempts after transient failure, got %d", ensureAttempts.Load())
	}

	// AlreadyExists treated as success.
	if err := mgr.EnsureRoom(ctx, "mumbo-existing", 12); err != nil {
		t.Fatalf("EnsureRoom already exists: %v", err)
	}

	// DeleteRoom success and NotFound idempotency.
	if err := mgr.DeleteRoom(ctx, "mumbo-lobby"); err != nil {
		t.Fatalf("DeleteRoom: %v", err)
	}
	if err := mgr.DeleteRoom(ctx, "mumbo-missing"); err != nil {
		t.Fatalf("DeleteRoom not found: %v", err)
	}

	// ListRooms.
	rooms, err := mgr.ListRooms(ctx)
	if err != nil {
		t.Fatalf("ListRooms: %v", err)
	}
	if len(rooms) != 1 || rooms[0].Name != "mumbo-root" || rooms[0].NumParticipants != 2 {
		t.Fatalf("unexpected rooms: %+v", rooms)
	}

	// ListParticipants.
	participants, err := mgr.ListParticipants(ctx, "mumbo-root")
	if err != nil {
		t.Fatalf("ListParticipants: %v", err)
	}
	if len(participants) != 2 {
		t.Fatalf("expected 2 participants, got %d", len(participants))
	}
	if participants[0].Identity != "alice" || !participants[0].IsMuted || participants[0].Name != "Alice" {
		t.Fatalf("unexpected participant[0]: %+v", participants[0])
	}
	if participants[1].Identity != "bob" || participants[1].IsMuted || participants[1].Name != "bob" {
		t.Fatalf("unexpected participant[1]: %+v", participants[1])
	}

	// Missing room returns empty slice without error.
	empty, err := mgr.ListParticipants(ctx, "mumbo-missing")
	if err != nil {
		t.Fatalf("ListParticipants missing: %v", err)
	}
	if len(empty) != 0 {
		t.Fatalf("expected empty participants, got %+v", empty)
	}
}
