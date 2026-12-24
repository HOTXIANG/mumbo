package livekit

import (
	"context"
	"encoding/base64"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync/atomic"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
	"google.golang.org/protobuf/proto"
)

func TestValidateMetadata(t *testing.T) {
	if err := ValidateMetadata(""); err != nil {
		t.Fatalf("empty metadata should be valid: %v", err)
	}
	if err := ValidateMetadata(strings.Repeat("a", MaxMetadataBytes)); err != nil {
		t.Fatalf("exact 2KiB ASCII metadata should be valid: %v", err)
	}
	if err := ValidateMetadata(strings.Repeat("a", MaxMetadataBytes+1)); !errors.Is(err, ErrInvalidMetadata) {
		t.Fatalf("expected ErrInvalidMetadata for 2KiB+1 ASCII, got %v", err)
	}
	// Multi-byte UTF-8: 600 runes of 4-byte emoji = 2400 bytes > 2048.
	emoji := strings.Repeat("😀", 600)
	if err := ValidateMetadata(emoji); !errors.Is(err, ErrInvalidMetadata) {
		t.Fatalf("expected ErrInvalidMetadata for >2KiB UTF-8 metadata, got %v", err)
	}
}

func TestValidateAttributes(t *testing.T) {
	got, err := ValidateAttributes(nil)
	if err != nil || got != nil {
		t.Fatalf("nil attributes: want (nil, nil), got (%v, %v)", got, err)
	}
	got, err = ValidateAttributes(map[string]string{})
	if err != nil || got != nil {
		t.Fatalf("empty attributes: want (nil, nil), got (%v, %v)", got, err)
	}

	input := map[string]string{"role": "speaker", "team": "alpha"}
	got, err = ValidateAttributes(input)
	if err != nil {
		t.Fatalf("valid attributes failed: %v", err)
	}
	input["role"] = "mutated"
	if got["role"] != "speaker" {
		t.Fatal("ValidateAttributes must return a cloned map")
	}

	cases := []struct {
		name  string
		attrs map[string]string
	}{
		{"reserved prefix lowercase", map[string]string{"lk.region": "us-west"}},
		{"reserved prefix uppercase", map[string]string{"LK.region": "us-west"}},
		{"reserved prefix mixed", map[string]string{"Lk.agent.id": "123"}},
		{"empty key", map[string]string{"": "v"}},
		{"whitespace key", map[string]string{"   ": "v"}},
		{"leading whitespace key", map[string]string{" role": "host"}},
		{"oversized key", map[string]string{strings.Repeat("k", MaxAttributeKeyBytes+1): "v"}},
		{"oversized total bytes", map[string]string{"a": strings.Repeat("x", MaxAttributesBytes)}},
		{"oversized utf8 bytes", map[string]string{"a": strings.Repeat("中", 700)}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := ValidateAttributes(tc.attrs); !errors.Is(err, ErrInvalidAttributes) {
				t.Fatalf("%s: expected ErrInvalidAttributes, got %v", tc.name, err)
			}
		})
	}

	tooMany := make(map[string]string, MaxAttributeCount+1)
	for i := range MaxAttributeCount + 1 {
		tooMany[strings.Repeat("a", i%5+1)+string(rune('0'+i%10))+string(rune('A'+i/10))] = "v"
	}
	if _, err := ValidateAttributes(tooMany); !errors.Is(err, ErrInvalidAttributes) {
		t.Fatalf("too many entries: expected ErrInvalidAttributes, got %v", err)
	}
}

func TestNormalizePublishSources(t *testing.T) {
	got, err := NormalizePublishSources(nil)
	if err != nil || got != nil {
		t.Fatalf("nil sources: want (nil, nil), got (%v, %v)", got, err)
	}
	got, err = NormalizePublishSources([]string{" MICROPHONE ", "screen_share", "microphone", "Camera", "SCREEN_SHARE_AUDIO"})
	if err != nil {
		t.Fatalf("NormalizePublishSources: %v", err)
	}
	want := []string{"microphone", "screen_share", "camera", "screen_share_audio"}
	if !slices.Equal(got, want) {
		t.Fatalf("want %v, got %v", want, got)
	}
	for _, bad := range [][]string{{"unknown"}, {""}, {"audio"}, {"microphone", "invalid"}} {
		if _, err := NormalizePublishSources(bad); !errors.Is(err, ErrInvalidPublishSource) {
			t.Fatalf("sources %v: expected ErrInvalidPublishSource, got %v", bad, err)
		}
	}
}

func TestPublishSourcesForChannel(t *testing.T) {
	cases := []struct {
		name             string
		allowScreenShare bool
		allowVideo       bool
		want             []string
	}{
		{"audio only default", false, false, []string{"microphone"}},
		{"screen share only", true, false, []string{"microphone", "screen_share", "screen_share_audio"}},
		{"video only", false, true, []string{"microphone", "camera"}},
		{"screen share and video", true, true, []string{"microphone", "screen_share", "screen_share_audio", "camera"}},
	}
	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			got := PublishSourcesForChannel(tc.allowScreenShare, tc.allowVideo)
			if !slices.Equal(got, tc.want) {
				t.Fatalf("PublishSourcesForChannel(%v, %v): want %v, got %v", tc.allowScreenShare, tc.allowVideo, tc.want, got)
			}
		})
	}
}

func TestMintJoinTokenFineGrainedGrantsAndAttributes(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)
	minter, err := NewMinter(apiKey, apiSecret, time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	// Zero-value request preserves default permissions and omits privileged claims.
	baseRes, err := minter.MintJoinToken(TokenRequest{
		Identity: "bob",
		RoomName: "mumbo-root",
	})
	if err != nil {
		t.Fatalf("MintJoinToken default: %v", err)
	}
	baseVerifier, err := auth.ParseAPIToken(baseRes.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken default: %v", err)
	}
	_, baseClaims, err := baseVerifier.Verify(apiSecret)
	if err != nil {
		t.Fatalf("Verify default: %v", err)
	}
	if !baseClaims.Video.GetCanPublish() || !baseClaims.Video.GetCanSubscribe() || !baseClaims.Video.GetCanPublishData() {
		t.Fatalf("unexpected default grants: %+v", baseClaims.Video)
	}
	if baseClaims.Video.Hidden || baseClaims.Video.Agent || baseClaims.Video.Recorder ||
		baseClaims.Video.CanSubscribeMetrics != nil || baseClaims.Video.CanUpdateOwnMetadata != nil ||
		len(baseClaims.Video.CanPublishSources) != 0 || len(baseClaims.Attributes) != 0 {
		t.Fatalf("expected no privileged grants/attributes by default, got video=%+v attrs=%v", baseClaims.Video, baseClaims.Attributes)
	}

	// Explicit fine-grained grants and attributes.
	canPub := true
	canSub := false
	canData := false
	canUpdateMeta := true
	canSubMetrics := true
	res, err := minter.MintJoinToken(TokenRequest{
		Identity:             "agent-1",
		DisplayName:          "Recorder Agent",
		RoomName:             "mumbo-stage",
		Metadata:             `{"role":"recorder"}`,
		Attributes:           map[string]string{"role": "agent", "tier": "pro"},
		CanPublish:           &canPub,
		CanSubscribe:         &canSub,
		CanPublishData:       &canData,
		CanPublishSources:    []string{"MICROPHONE", "screen_share"},
		CanUpdateOwnMetadata: &canUpdateMeta,
		CanSubscribeMetrics:  &canSubMetrics,
		Hidden:               true,
		Agent:                true,
		Recorder:             true,
	})
	if err != nil {
		t.Fatalf("MintJoinToken fine-grained: %v", err)
	}

	verifier, err := auth.ParseAPIToken(res.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	_, claims, err := verifier.Verify(apiSecret)
	if err != nil {
		t.Fatalf("Verify: %v", err)
	}
	v := claims.Video
	if v == nil || !v.RoomJoin || v.Room != "mumbo-stage" {
		t.Fatalf("unexpected room grant: %+v", v)
	}
	if !v.GetCanPublish() || v.GetCanSubscribe() || v.GetCanPublishData() {
		t.Fatalf("unexpected pub/sub/data grants: %+v", v)
	}
	if !slices.Equal(v.CanPublishSources, []string{"microphone", "screen_share"}) {
		t.Fatalf("unexpected canPublishSources: %v", v.CanPublishSources)
	}
	if !v.GetCanUpdateOwnMetadata() || !v.GetCanSubscribeMetrics() {
		t.Fatalf("expected canUpdateOwnMetadata and canSubscribeMetrics true: %+v", v)
	}
	if !v.Hidden || !v.Agent || !v.Recorder {
		t.Fatalf("expected hidden/agent/recorder true: %+v", v)
	}
	if claims.Attributes["role"] != "agent" || claims.Attributes["tier"] != "pro" {
		t.Fatalf("unexpected attributes: %+v", claims.Attributes)
	}

	// Verify JWT JSON claim names align with LiveKit protocol.
	parts := strings.Split(res.Token, ".")
	raw, err := base64.RawURLEncoding.DecodeString(parts[1])
	if err != nil {
		t.Fatalf("decode JWT payload: %v", err)
	}
	var payload map[string]any
	if err := json.Unmarshal(raw, &payload); err != nil {
		t.Fatalf("unmarshal JWT payload: %v", err)
	}
	if _, ok := payload["attributes"]; !ok {
		t.Fatalf("expected attributes claim in JWT payload: %v", payload)
	}

	// Reject reserved prefix, oversized metadata, and invalid publish source.
	if _, err := minter.MintJoinToken(TokenRequest{
		Identity:   "eve",
		RoomName:   "mumbo-root",
		Attributes: map[string]string{"lk.admin": "true"},
	}); !errors.Is(err, ErrInvalidAttributes) {
		t.Fatalf("expected ErrInvalidAttributes, got %v", err)
	}
	if _, err := minter.MintJoinToken(TokenRequest{
		Identity: "eve",
		RoomName: "mumbo-root",
		Metadata: strings.Repeat("m", MaxMetadataBytes+1),
	}); !errors.Is(err, ErrInvalidMetadata) {
		t.Fatalf("expected ErrInvalidMetadata, got %v", err)
	}
	if _, err := minter.MintJoinToken(TokenRequest{
		Identity:          "eve",
		RoomName:          "mumbo-root",
		CanPublishSources: []string{"bogus"},
	}); !errors.Is(err, ErrInvalidPublishSource) {
		t.Fatalf("expected ErrInvalidPublishSource, got %v", err)
	}
}

func TestTwirpRoomManagerACLAndMetadataRPCs(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	var (
		updateMetaAttempts atomic.Int32
		updateSubsAttempts atomic.Int32
	)

	verifyAdminGrant := func(t *testing.T, r *http.Request, room string) {
		t.Helper()
		hdr := r.Header.Get("Authorization")
		if !strings.HasPrefix(hdr, "Bearer ") {
			t.Fatalf("missing Bearer header on %s", r.URL.Path)
		}
		verifier, err := auth.ParseAPIToken(strings.TrimPrefix(hdr, "Bearer "))
		if err != nil {
			t.Fatalf("ParseAPIToken: %v", err)
		}
		_, claims, err := verifier.Verify(apiSecret)
		if err != nil {
			t.Fatalf("Verify: %v", err)
		}
		if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room != room {
			t.Fatalf("unexpected VideoGrant on %s: %+v", r.URL.Path, claims.Video)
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

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		body, _ := io.ReadAll(r.Body)
		switch r.URL.Path {
		case "/twirp/livekit.RoomService/UpdateRoomMetadata":
			var req lkproto.UpdateRoomMetadataRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal UpdateRoomMetadataRequest: %v", err)
			}
			verifyAdminGrant(t, r, req.Room)
			switch req.Room {
			case "missing-room":
				writeTwirpError(w, twirp.NotFound, "room not found")
			case "retry-room":
				if updateMetaAttempts.Add(1) == 1 {
					writeTwirpError(w, twirp.Unavailable, "transient")
					return
				}
				writeProto(w, &lkproto.Room{Name: req.Room, Metadata: req.Metadata, NumParticipants: 2, MaxParticipants: 10})
			default:
				writeProto(w, &lkproto.Room{Name: req.Room, Metadata: req.Metadata, NumParticipants: 1, MaxParticipants: 5})
			}

		case "/twirp/livekit.RoomService/UpdateSubscriptions":
			var req lkproto.UpdateSubscriptionsRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal UpdateSubscriptionsRequest: %v", err)
			}
			verifyAdminGrant(t, r, req.Room)
			switch req.Identity {
			case "missing":
				writeTwirpError(w, twirp.NotFound, "participant not found")
			case "retry":
				if updateSubsAttempts.Add(1) == 1 {
					writeTwirpError(w, twirp.Unavailable, "transient")
					return
				}
				if !slices.Equal(req.TrackSids, []string{"TR_1", "TR_2"}) || req.Subscribe {
					t.Fatalf("unexpected UpdateSubscriptions request: %+v", &req)
				}
				writeProto(w, &lkproto.UpdateSubscriptionsResponse{})
			default:
				if !slices.Equal(req.TrackSids, []string{"TR_1", "TR_2"}) || !req.Subscribe {
					t.Fatalf("unexpected UpdateSubscriptions request: %+v", &req)
				}
				writeProto(w, &lkproto.UpdateSubscriptionsResponse{})
			}

		case "/twirp/livekit.RoomService/ListRooms":
			writeProto(w, &lkproto.ListRoomsResponse{
				Rooms: []*lkproto.Room{
					{Name: "mumbo-root", NumParticipants: 1, MaxParticipants: 10, Metadata: `{"topic":"lobby"}`},
				},
			})

		case "/twirp/livekit.RoomService/ListParticipants":
			var req lkproto.ListParticipantsRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal ListParticipantsRequest: %v", err)
			}
			verifyAdminGrant(t, r, req.Room)
			writeProto(w, &lkproto.ListParticipantsResponse{
				Participants: []*lkproto.ParticipantInfo{
					{
						Identity:   "agent-1",
						Name:       "Agent",
						Kind:       lkproto.ParticipantInfo_AGENT,
						Metadata:   `{"bot":true}`,
						Attributes: map[string]string{"role": "assistant"},
						Permission: &lkproto.ParticipantPermission{
							CanSubscribe:        true,
							CanPublish:          true,
							CanPublishData:      true,
							CanPublishSources:   []lkproto.TrackSource{lkproto.TrackSource_MICROPHONE},
							CanUpdateMetadata:   true,
							CanSubscribeMetrics: true,
							Hidden:              true,
						},
					},
				},
			})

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
		WithJitterSource(func() float64 { return 0 }),
	)
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	ctx := context.Background()

	// UpdateRoomMetadata success + retry + not found + validation.
	snap, err := mgr.UpdateRoomMetadata(ctx, "retry-room", `{"topic":"stage"}`)
	if err != nil {
		t.Fatalf("UpdateRoomMetadata retry: %v", err)
	}
	if updateMetaAttempts.Load() != 2 {
		t.Fatalf("expected 2 attempts for UpdateRoomMetadata, got %d", updateMetaAttempts.Load())
	}
	if snap == nil || snap.Metadata != `{"topic":"stage"}` || snap.NumParticipants != 2 {
		t.Fatalf("unexpected room snapshot: %+v", snap)
	}
	if _, err := mgr.UpdateRoomMetadata(ctx, "missing-room", `{"a":1}`); !errors.Is(err, ErrRoomNotFound) {
		t.Fatalf("expected ErrRoomNotFound, got %v", err)
	}
	if _, err := mgr.UpdateRoomMetadata(ctx, "", "x"); err == nil {
		t.Fatal("expected error for empty roomName")
	}
	if _, err := mgr.UpdateRoomMetadata(ctx, "mumbo-root", strings.Repeat("x", MaxMetadataBytes+1)); !errors.Is(err, ErrInvalidMetadata) {
		t.Fatalf("expected ErrInvalidMetadata, got %v", err)
	}

	// UpdateSubscriptions success + dedupe + retry + not found + validation.
	if err := mgr.UpdateSubscriptions(ctx, "mumbo-root", "alice", []string{" TR_1 ", "TR_2", "TR_1"}, true); err != nil {
		t.Fatalf("UpdateSubscriptions: %v", err)
	}
	if err := mgr.UpdateSubscriptions(ctx, "mumbo-root", "retry", []string{"TR_1", "TR_2"}, false); err != nil {
		t.Fatalf("UpdateSubscriptions retry: %v", err)
	}
	if updateSubsAttempts.Load() != 2 {
		t.Fatalf("expected 2 attempts for UpdateSubscriptions, got %d", updateSubsAttempts.Load())
	}
	if err := mgr.UpdateSubscriptions(ctx, "mumbo-root", "missing", []string{"TR_1"}, true); !errors.Is(err, ErrParticipantNotFound) {
		t.Fatalf("expected ErrParticipantNotFound, got %v", err)
	}
	if err := mgr.UpdateSubscriptions(ctx, "", "alice", []string{"TR_1"}, true); !errors.Is(err, ErrInvalidSubscriptionRequest) {
		t.Fatalf("expected ErrInvalidSubscriptionRequest for empty room, got %v", err)
	}
	if err := mgr.UpdateSubscriptions(ctx, "mumbo-root", "", []string{"TR_1"}, true); !errors.Is(err, ErrInvalidSubscriptionRequest) {
		t.Fatalf("expected ErrInvalidSubscriptionRequest for empty identity, got %v", err)
	}
	if err := mgr.UpdateSubscriptions(ctx, "mumbo-root", "alice", nil, true); !errors.Is(err, ErrInvalidSubscriptionRequest) {
		t.Fatalf("expected ErrInvalidSubscriptionRequest for empty track list, got %v", err)
	}
	if err := mgr.UpdateSubscriptions(ctx, "mumbo-root", "alice", []string{"TR_1", " "}, true); !errors.Is(err, ErrInvalidSubscriptionRequest) {
		t.Fatalf("expected ErrInvalidSubscriptionRequest for blank track SID, got %v", err)
	}

	// ListRooms exposes Metadata.
	rooms, err := mgr.ListRooms(ctx)
	if err != nil || len(rooms) != 1 || rooms[0].Metadata != `{"topic":"lobby"}` {
		t.Fatalf("unexpected rooms: %+v err=%v", rooms, err)
	}

	// ListParticipants exposes attributes, metadata, and role/permission flags.
	parts, err := mgr.ListParticipants(ctx, "mumbo-root")
	if err != nil || len(parts) != 1 {
		t.Fatalf("unexpected participants: %+v err=%v", parts, err)
	}
	p := parts[0]
	if p.Metadata != `{"bot":true}` || p.Attributes["role"] != "assistant" ||
		!p.Hidden || !p.Agent || !p.CanUpdateMetadata || !p.CanSubscribeMetrics ||
		!slices.Equal(p.CanPublishSources, []string{"microphone"}) {
		t.Fatalf("unexpected participant snapshot fields: %+v", p)
	}
}
