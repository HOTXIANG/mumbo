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

func TestComputeRetryDelayCapAndJitter(t *testing.T) {
	mgr, err := NewTwirpRoomManager(
		"ws://127.0.0.1:7880",
		"devkey",
		"super-secret-dev-key-at-least-32-bytes",
		WithRetryBaseDelay(100*time.Millisecond),
		WithRetryMaxDelay(350*time.Millisecond),
		WithJitterSource(func() float64 { return 1.0 }),
	)
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	if got := mgr.computeRetryDelay(0); got != 100*time.Millisecond {
		t.Fatalf("attempt 0: want 100ms, got %v", got)
	}
	if got := mgr.computeRetryDelay(1); got != 200*time.Millisecond {
		t.Fatalf("attempt 1: want 200ms, got %v", got)
	}
	if got := mgr.computeRetryDelay(2); got != 350*time.Millisecond {
		t.Fatalf("attempt 2 (capped): want 350ms, got %v", got)
	}
	if got := mgr.computeRetryDelay(100); got != 350*time.Millisecond {
		t.Fatalf("attempt 100 (overflow-safe cap): want 350ms, got %v", got)
	}

	mgr.jitterFn = func() float64 { return 0.5 }
	if got := mgr.computeRetryDelay(1); got != 100*time.Millisecond {
		t.Fatalf("attempt 1 with 0.5 jitter: want 100ms, got %v", got)
	}

	mgr.jitterFn = func() float64 { return -0.5 }
	if got := mgr.computeRetryDelay(1); got != 0 {
		t.Fatalf("attempt 1 with negative jitter clamped: want 0, got %v", got)
	}
}

func TestIsRetryableError(t *testing.T) {
	if isRetryableError(context.Canceled) {
		t.Fatal("context.Canceled must not be retryable")
	}
	if isRetryableError(context.DeadlineExceeded) {
		t.Fatal("context.DeadlineExceeded must not be retryable")
	}
	if isRetryableError(twirp.NewError(twirp.InvalidArgument, "bad")) {
		t.Fatal("InvalidArgument must not be retryable")
	}
	if !isRetryableError(twirp.NewError(twirp.Unavailable, "down")) {
		t.Fatal("Unavailable must be retryable")
	}
	if !isRetryableError(twirp.NewError(twirp.ResourceExhausted, "busy")) {
		t.Fatal("ResourceExhausted must be retryable")
	}
}

func TestRevokeParticipantTokens(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	var lastReq atomic.Pointer[lkproto.RoomParticipantIdentity]
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/twirp/livekit.RoomService/RemoveParticipant" {
			t.Fatalf("unexpected path: %s", r.URL.Path)
		}
		hdr := r.Header.Get("Authorization")
		if !strings.HasPrefix(hdr, "Bearer ") {
			t.Fatalf("missing Bearer auth header")
		}
		verifier, err := auth.ParseAPIToken(strings.TrimPrefix(hdr, "Bearer "))
		if err != nil {
			t.Fatalf("ParseAPIToken: %v", err)
		}
		_, claims, err := verifier.Verify(apiSecret)
		if err != nil {
			t.Fatalf("Verify: %v", err)
		}
		body, _ := io.ReadAll(r.Body)
		var req lkproto.RoomParticipantIdentity
		if err := proto.Unmarshal(body, &req); err != nil {
			t.Fatalf("unmarshal RoomParticipantIdentity: %v", err)
		}
		if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room != req.Room {
			t.Fatalf("expected RoomAdmin grant for room %q, got %+v", req.Room, claims.Video)
		}
		lastReq.Store(&req)
		if req.Identity == "gone" {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`{"code":"not_found","msg":"participant not found"}`))
			return
		}
		raw, err := proto.Marshal(&lkproto.RemoveParticipantResponse{})
		if err != nil {
			t.Fatalf("marshal response: %v", err)
		}
		w.Header().Set("Content-Type", "application/protobuf")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(raw)
	}))
	defer srv.Close()

	mgr, err := NewTwirpRoomManager("ws://"+strings.TrimPrefix(srv.URL, "http://"), apiKey, apiSecret)
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	ctx := context.Background()
	cutoff := time.Now().UTC().Truncate(time.Second)
	if err := mgr.RevokeParticipantTokens(ctx, TokenRevocationRequest{
		RoomName:     "mumbo-root",
		Identity:     "alice",
		RevokeBefore: cutoff,
	}); err != nil {
		t.Fatalf("RevokeParticipantTokens with cutoff: %v", err)
	}
	got := lastReq.Load()
	if got.GetRoom() != "mumbo-root" || got.GetIdentity() != "alice" || got.GetRevokeTokenTs() != cutoff.Unix() {
		t.Fatalf("unexpected RemoveParticipant request: room=%q identity=%q ts=%d (want ts=%d)",
			got.GetRoom(), got.GetIdentity(), got.GetRevokeTokenTs(), cutoff.Unix())
	}

	// Zero RevokeBefore sends revoke_token_ts=0 and treats NotFound as idempotent success.
	if err := mgr.RevokeParticipantTokens(ctx, TokenRevocationRequest{
		RoomName: "mumbo-root",
		Identity: "gone",
	}); err != nil {
		t.Fatalf("RevokeParticipantTokens not found: %v", err)
	}
	if ts := lastReq.Load().GetRevokeTokenTs(); ts != 0 {
		t.Fatalf("expected revoke_token_ts=0, got %d", ts)
	}

	// Validation errors fail fast without touching the server.
	if err := mgr.RevokeParticipantTokens(ctx, TokenRevocationRequest{Identity: "alice"}); !errors.Is(err, ErrInvalidRevocationRequest) {
		t.Fatalf("expected ErrInvalidRevocationRequest, got %v", err)
	}
	if err := mgr.RevokeParticipantTokens(ctx, TokenRevocationRequest{
		RoomName:     "mumbo-root",
		Identity:     "alice",
		RevokeBefore: time.Now().Add(-5 * time.Minute),
	}); !errors.Is(err, ErrInvalidRevokeTokenTs) {
		t.Fatalf("expected ErrInvalidRevokeTokenTs, got %v", err)
	}
}

func TestTwirpRoomManagerGetParticipantStats(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	var attempts atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/twirp/livekit.RoomService/GetParticipant" {
			http.NotFound(w, r)
			return
		}
		attempts.Add(1)
		hdr := r.Header.Get("Authorization")
		verifier, err := auth.ParseAPIToken(strings.TrimPrefix(hdr, "Bearer "))
		if err != nil {
			t.Fatalf("ParseAPIToken: %v", err)
		}
		_, claims, err := verifier.Verify(apiSecret)
		if err != nil {
			t.Fatalf("Verify: %v", err)
		}
		if claims.Video == nil || !claims.Video.RoomAdmin || (claims.Video.Room != "mumbo-root" && claims.Video.Room != "mumbo-uncreated") {
			t.Fatalf("GetParticipant missing roomAdmin grant: %+v", claims.Video)
		}

		body, _ := io.ReadAll(r.Body)
		var req lkproto.RoomParticipantIdentity
		if err := proto.Unmarshal(body, &req); err != nil {
			t.Fatalf("unmarshal request: %v", err)
		}
		if req.GetRoom() == "mumbo-uncreated" {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(twirp.Unavailable))
			_, _ = w.Write([]byte(`{"code":"unavailable","msg":"no response from servers"}`))
			return
		}
		if req.GetIdentity() == "missing" {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`{"code":"not_found","msg":"participant does not exist"}`))
			return
		}

		info := &lkproto.ParticipantInfo{
			Sid:         "PA_123",
			Identity:    req.GetIdentity(),
			Name:        "Alice",
			State:       lkproto.ParticipantInfo_ACTIVE,
			JoinedAtMs:  1766600000000,
			Region:      "us-west-2",
			IsPublisher: true,
			Permission: &lkproto.ParticipantPermission{
				CanPublish:     true,
				CanSubscribe:   true,
				CanPublishData: false,
			},
			Tracks: []*lkproto.TrackInfo{
				{
					Sid:       "TR_audio_1",
					Name:      "mic",
					Type:      lkproto.TrackType_AUDIO,
					Source:    lkproto.TrackSource_MICROPHONE,
					MimeType:  "audio/opus",
					Muted:     false,
					Simulcast: false,
				},
				{
					Sid:       "TR_video_1",
					Name:      "cam",
					Type:      lkproto.TrackType_VIDEO,
					Source:    lkproto.TrackSource_CAMERA,
					MimeType:  "video/vp8",
					Muted:     true,
					Simulcast: true,
					Width:     1280,
					Height:    720,
					Codecs: []*lkproto.SimulcastCodecInfo{
						{MimeType: "video/vp8"},
						{MimeType: "video/vp8"},
						{MimeType: "video/h264"},
					},
				},
			},
		}
		raw, err := proto.Marshal(info)
		if err != nil {
			http.Error(w, err.Error(), http.StatusInternalServerError)
			return
		}
		w.Header().Set("Content-Type", "application/protobuf")
		_, _ = w.Write(raw)
	}))
	defer srv.Close()

	mgr, err := NewTwirpRoomManager(srv.URL, apiKey, apiSecret, WithMaxAttempts(3), WithRetryBaseDelay(time.Millisecond))
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	snap, err := mgr.GetParticipant(context.Background(), "mumbo-root", "alice")
	if err != nil {
		t.Fatalf("GetParticipant: %v", err)
	}
	if snap.SID != "PA_123" || snap.Identity != "alice" || snap.Name != "Alice" || snap.State != "active" {
		t.Fatalf("unexpected participant snapshot: %+v", snap)
	}
	if !snap.IsPublisher || snap.Region != "us-west-2" {
		t.Fatalf("expected IsPublisher=true and Region=us-west-2, got %+v", snap)
	}
	if !snap.Permission.CanPublish || !snap.Permission.CanSubscribe || snap.Permission.CanPublishData {
		t.Fatalf("unexpected permissions: %+v", snap.Permission)
	}
	if len(snap.Tracks) != 2 {
		t.Fatalf("expected 2 tracks, got %d", len(snap.Tracks))
	}
	if snap.Tracks[0].Source != "microphone" || snap.Tracks[0].MimeType != "audio/opus" || snap.Tracks[0].Muted {
		t.Fatalf("unexpected audio track: %+v", snap.Tracks[0])
	}
	if !snap.Tracks[1].Simulcast || snap.Tracks[1].Width != 1280 || len(snap.Tracks[1].Codecs) != 2 {
		t.Fatalf("unexpected video track: %+v", snap.Tracks[1])
	}

	if _, err := mgr.GetParticipant(context.Background(), "mumbo-root", "missing"); !errors.Is(err, ErrParticipantNotFound) {
		t.Fatalf("expected ErrParticipantNotFound, got %v", err)
	}

	// Uncreated room (LiveKit v1.14.1 ErrNoResponse) maps to ErrParticipantNotFound without retries.
	attempts.Store(0)
	if _, err := mgr.GetParticipant(context.Background(), "mumbo-uncreated", "alice"); !errors.Is(err, ErrParticipantNotFound) {
		t.Fatalf("uncreated room: expected ErrParticipantNotFound, got %v", err)
	}
	if got := attempts.Load(); got != 1 {
		t.Fatalf("uncreated room: expected 1 attempt, got %d", got)
	}
}

func TestIsUncreatedRoomErrorAndListParticipants(t *testing.T) {
	if !IsUncreatedRoomError(ErrRoomNotFound) {
		t.Fatal("expected ErrRoomNotFound to match IsUncreatedRoomError")
	}
	if !IsUncreatedRoomError(twirp.NewError(twirp.NotFound, "room does not exist")) {
		t.Fatal("expected twirp.NotFound to match IsUncreatedRoomError")
	}
	if !IsUncreatedRoomError(twirp.NewError(twirp.Unavailable, "  No response from servers  ")) {
		t.Fatal("expected LiveKit v1.14.1 ErrNoResponse to match IsUncreatedRoomError")
	}
	if IsUncreatedRoomError(twirp.NewError(twirp.Unavailable, "service unavailable")) {
		t.Fatal("generic twirp.Unavailable must not match IsUncreatedRoomError")
	}
	if IsUncreatedRoomError(twirp.NewError(twirp.Internal, "no response from servers")) {
		t.Fatal("non-unavailable twirp error must not match IsUncreatedRoomError")
	}
	if IsUncreatedRoomError(nil) {
		t.Fatal("nil error must not match IsUncreatedRoomError")
	}

	var attempts atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/twirp/livekit.RoomService/ListParticipants" {
			t.Fatalf("unexpected path: %s", r.URL.Path)
		}
		attempts.Add(1)
		body, _ := io.ReadAll(r.Body)
		var req lkproto.ListParticipantsRequest
		if err := proto.Unmarshal(body, &req); err != nil {
			t.Fatalf("unmarshal: %v", err)
		}
		w.Header().Set("Content-Type", "application/json")
		if req.Room == "mumbo-uncreated" {
			w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(twirp.Unavailable))
			_, _ = w.Write([]byte(`{"code":"unavailable","msg":"no response from servers"}`))
			return
		}
		w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(twirp.Unavailable))
		_, _ = w.Write([]byte(`{"code":"unavailable","msg":"upstream down"}`))
	}))
	defer srv.Close()

	mgr, err := NewTwirpRoomManager(
		"ws://"+strings.TrimPrefix(srv.URL, "http://"),
		"devkey",
		"super-secret-dev-key-at-least-32-bytes",
		WithMaxAttempts(3),
		WithRetryBaseDelay(time.Millisecond),
	)
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	// Uncreated room returns empty slice in a single attempt (no retry storm).
	list, err := mgr.ListParticipants(context.Background(), "mumbo-uncreated")
	if err != nil {
		t.Fatalf("ListParticipants uncreated: unexpected err %v", err)
	}
	if len(list) != 0 {
		t.Fatalf("expected empty list, got %+v", list)
	}
	if got := attempts.Load(); got != 1 {
		t.Fatalf("expected 1 attempt for uncreated room, got %d", got)
	}

	// Generic unavailable still retries and surfaces an error.
	attempts.Store(0)
	if _, err := mgr.ListParticipants(context.Background(), "mumbo-broken"); err == nil {
		t.Fatal("expected error for generic unavailable")
	}
	if got := attempts.Load(); got != 3 {
		t.Fatalf("expected 3 attempts for generic unavailable, got %d", got)
	}
}
