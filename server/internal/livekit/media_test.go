package livekit

import (
	"context"
	"encoding/json"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync/atomic"
	"testing"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
	"google.golang.org/protobuf/proto"
)

func decodeProtoBody(t *testing.T, r *http.Request, dst proto.Message) {
	t.Helper()
	raw, err := io.ReadAll(r.Body)
	if err != nil {
		t.Fatalf("read body: %v", err)
	}
	if err := proto.Unmarshal(raw, dst); err != nil {
		t.Fatalf("unmarshal proto: %v", err)
	}
}

func writeProtoResponse(t *testing.T, w http.ResponseWriter, msg proto.Message) {
	t.Helper()
	raw, err := proto.Marshal(msg)
	if err != nil {
		t.Fatalf("marshal proto: %v", err)
	}
	w.Header().Set("Content-Type", "application/protobuf")
	w.WriteHeader(http.StatusOK)
	_, _ = w.Write(raw)
}

func assertBearerGrant(t *testing.T, r *http.Request, apiKey, apiSecret string) *auth.ClaimGrants {
	t.Helper()
	authHeader := r.Header.Get("Authorization")
	if !strings.HasPrefix(authHeader, "Bearer ") {
		t.Fatalf("missing bearer header: %q", authHeader)
	}
	token := strings.TrimPrefix(authHeader, "Bearer ")
	verifier, err := auth.ParseAPIToken(token)
	if err != nil {
		t.Fatalf("parse api token: %v", err)
	}
	_, grants, err := verifier.Verify(apiSecret)
	if err != nil {
		t.Fatalf("verify api token: %v", err)
	}
	if verifier.Identity() != "" && verifier.APIKey() != apiKey {
		t.Fatalf("unexpected api key %q", verifier.APIKey())
	}
	return grants
}

func TestTwirpEgressLifecycleAndRetry(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-value-for-testing-123"
	)
	var listAttempts atomic.Int32
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		grants := assertBearerGrant(t, r, apiKey, apiSecret)
		if !grants.Video.RoomRecord {
			t.Fatalf("expected RoomRecord grant, got %+v", grants.Video)
		}
		switch r.URL.Path {
		case "/twirp/livekit.Egress/StartRoomCompositeEgress":
			var req lkproto.RoomCompositeEgressRequest
			decodeProtoBody(t, r, &req)
			if req.GetRoomName() != "mumbo-room-1" || !req.GetAudioOnly() {
				t.Fatalf("unexpected start request: %+v", &req)
			}
			fileOutputs := req.GetFileOutputs()
			if len(fileOutputs) != 1 || fileOutputs[0].GetFileType() != lkproto.EncodedFileType_MP4 || fileOutputs[0].GetS3().GetBucket() != "recordings" {
				t.Fatalf("unexpected file outputs: %+v", fileOutputs)
			}
			writeProtoResponse(t, w, &lkproto.EgressInfo{
				EgressId:  "EG_123",
				RoomName:  req.GetRoomName(),
				Status:    lkproto.EgressStatus_EGRESS_STARTING,
				StartedAt: 1700000000000000000,
			})
		case "/twirp/livekit.Egress/ListEgress":
			if listAttempts.Add(1) == 1 {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(http.StatusServiceUnavailable)
				_, _ = w.Write([]byte(`{"code":"unavailable","msg":"temporary"}`))
				return
			}
			var req lkproto.ListEgressRequest
			decodeProtoBody(t, r, &req)
			if req.GetRoomName() != "mumbo-room-1" || !req.GetActive() {
				t.Fatalf("unexpected list request: %+v", &req)
			}
			writeProtoResponse(t, w, &lkproto.ListEgressResponse{
				Items: []*lkproto.EgressInfo{
					{EgressId: "EG_123", RoomName: "mumbo-room-1", Status: lkproto.EgressStatus_EGRESS_ACTIVE},
				},
			})
		case "/twirp/livekit.Egress/StopEgress":
			var req lkproto.StopEgressRequest
			decodeProtoBody(t, r, &req)
			if req.GetEgressId() == "EG_MISSING" {
				twirpErr := twirp.NewError(twirp.NotFound, "missing")
				_ = twirp.WriteError(w, twirpErr)
				return
			}
			writeProtoResponse(t, w, &lkproto.EgressInfo{
				EgressId: req.GetEgressId(),
				RoomName: "mumbo-room-1",
				Status:   lkproto.EgressStatus_EGRESS_ENDING,
			})
		default:
			t.Fatalf("unexpected path: %s", r.URL.Path)
		}
	}))
	defer srv.Close()

	mgr, err := NewTwirpRoomManager(srv.URL, apiKey, apiSecret, WithRetryBaseDelay(0), WithMaxAttempts(2))
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	started, err := mgr.StartRoomCompositeEgress(context.Background(), StartRoomCompositeEgressRequest{
		RoomName:  "mumbo-room-1",
		AudioOnly: true,
		FileType:  "mp4",
		Filepath:  "rooms/{room_name}.mp4",
		S3: &EgressS3Config{
			AccessKey: "AKIA_TEST_KEY",
			Secret:    "SUPER_SECRET_S3_VALUE",
			Bucket:    "recordings",
			Region:    "us-east-1",
		},
	})
	if err != nil {
		t.Fatalf("StartRoomCompositeEgress: %v", err)
	}
	if started.EgressID != "EG_123" || started.Status != "EGRESS_STARTING" {
		t.Fatalf("unexpected started snapshot: %+v", started)
	}
	rawJSON, _ := json.Marshal(started)
	if strings.Contains(string(rawJSON), "SUPER_SECRET_S3_VALUE") || strings.Contains(string(rawJSON), "AKIA_TEST_KEY") {
		t.Fatalf("egress snapshot leaked storage credentials: %s", rawJSON)
	}

	list, err := mgr.ListEgress(context.Background(), "mumbo-room-1", true)
	if err != nil {
		t.Fatalf("ListEgress: %v", err)
	}
	if len(list) != 1 || list[0].EgressID != "EG_123" || listAttempts.Load() != 2 {
		t.Fatalf("unexpected list result=%+v attempts=%d", list, listAttempts.Load())
	}

	stopped, err := mgr.StopEgress(context.Background(), "EG_123")
	if err != nil {
		t.Fatalf("StopEgress: %v", err)
	}
	if stopped.Status != "EGRESS_ENDING" {
		t.Fatalf("unexpected stopped snapshot: %+v", stopped)
	}

	if _, err := mgr.StopEgress(context.Background(), "EG_MISSING"); !errors.Is(err, ErrEgressNotFound) {
		t.Fatalf("expected ErrEgressNotFound, got %v", err)
	}

	if _, err := mgr.StartRoomCompositeEgress(context.Background(), StartRoomCompositeEgressRequest{}); !errors.Is(err, ErrInvalidEgressRequest) {
		t.Fatalf("expected ErrInvalidEgressRequest, got %v", err)
	}
}

func TestTwirpIngressLifecycleOmitsStreamKey(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-value-for-testing-123"
		streamKey = "sk-rtmp-never-expose-me"
	)
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		grants := assertBearerGrant(t, r, apiKey, apiSecret)
		if !grants.Video.IngressAdmin {
			t.Fatalf("expected IngressAdmin grant, got %+v", grants.Video)
		}
		switch r.URL.Path {
		case "/twirp/livekit.Ingress/CreateIngress":
			var req lkproto.CreateIngressRequest
			decodeProtoBody(t, r, &req)
			if req.GetInputType() != lkproto.IngressInput_RTMP_INPUT || req.GetRoomName() != "mumbo-radio" {
				t.Fatalf("unexpected create ingress req: %+v", &req)
			}
			writeProtoResponse(t, w, &lkproto.IngressInfo{
				IngressId:           "IN_123",
				Name:                req.GetName(),
				StreamKey:           streamKey,
				Url:                 "rtmp://localhost:1935/live",
				InputType:           req.GetInputType(),
				RoomName:            req.GetRoomName(),
				ParticipantIdentity: req.GetParticipantIdentity(),
				State: &lkproto.IngressState{
					Status: lkproto.IngressState_ENDPOINT_INACTIVE,
				},
			})
		case "/twirp/livekit.Ingress/ListIngress":
			writeProtoResponse(t, w, &lkproto.ListIngressResponse{
				Items: []*lkproto.IngressInfo{
					{
						IngressId:           "IN_123",
						StreamKey:           streamKey,
						RoomName:            "mumbo-radio",
						ParticipantIdentity: "dj-bot",
						InputType:           lkproto.IngressInput_RTMP_INPUT,
					},
				},
			})
		case "/twirp/livekit.Ingress/DeleteIngress":
			var req lkproto.DeleteIngressRequest
			decodeProtoBody(t, r, &req)
			if req.GetIngressId() == "IN_MISSING" {
				_ = twirp.WriteError(w, twirp.NewError(twirp.NotFound, "missing"))
				return
			}
			writeProtoResponse(t, w, &lkproto.IngressInfo{
				IngressId: req.GetIngressId(),
				RoomName:  "mumbo-radio",
			})
		default:
			t.Fatalf("unexpected path: %s", r.URL.Path)
		}
	}))
	defer srv.Close()

	mgr, err := NewTwirpRoomManager(srv.URL, apiKey, apiSecret, WithRetryBaseDelay(0))
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	created, err := mgr.CreateIngress(context.Background(), CreateIngressRequest{
		InputType:           "RTMP_INPUT",
		Name:                "Radio Feed",
		RoomName:            "mumbo-radio",
		ParticipantIdentity: "dj-bot",
	})
	if err != nil {
		t.Fatalf("CreateIngress: %v", err)
	}
	if created.IngressID != "IN_123" || !created.HasStreamKey {
		t.Fatalf("unexpected created ingress: %+v", created)
	}
	rawJSON, _ := json.Marshal(created)
	if strings.Contains(string(rawJSON), streamKey) {
		t.Fatalf("ingress snapshot leaked stream_key: %s", rawJSON)
	}

	items, err := mgr.ListIngress(context.Background(), "mumbo-radio")
	if err != nil {
		t.Fatalf("ListIngress: %v", err)
	}
	if len(items) != 1 || !items[0].HasStreamKey {
		t.Fatalf("unexpected ingress list: %+v", items)
	}
	listJSON, _ := json.Marshal(items)
	if strings.Contains(string(listJSON), streamKey) {
		t.Fatalf("ingress list leaked stream_key: %s", listJSON)
	}

	if _, err := mgr.DeleteIngress(context.Background(), "IN_123"); err != nil {
		t.Fatalf("DeleteIngress: %v", err)
	}
	if _, err := mgr.DeleteIngress(context.Background(), "IN_MISSING"); !errors.Is(err, ErrIngressNotFound) {
		t.Fatalf("expected ErrIngressNotFound, got %v", err)
	}
	if _, err := mgr.CreateIngress(context.Background(), CreateIngressRequest{InputType: "URL_INPUT", RoomName: "r", ParticipantIdentity: "p"}); !errors.Is(err, ErrInvalidIngressRequest) {
		t.Fatalf("expected ErrInvalidIngressRequest for missing URL, got %v", err)
	}
}

func TestTwirpIngressWithSecretAndWHIPVideoOptions(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-value-for-testing-123"
		streamKey = "sk-whip-one-time-secret"
	)

	// Verify BuildWHIPVideoOptions presets.
	for _, empty := range []string{"", "  ", "bypass", "BYPASS"} {
		norm, transcode, video, err := BuildWHIPVideoOptions(empty)
		if err != nil {
			t.Fatalf("BuildWHIPVideoOptions(%q): unexpected err %v", empty, err)
		}
		if norm != WHIPPresetBypass || transcode || video != nil {
			t.Fatalf("BuildWHIPVideoOptions(%q): got norm=%q transcode=%v video=%v", empty, norm, transcode, video)
		}
	}

	norm, transcode, video720, err := BuildWHIPVideoOptions("720p30")
	if err != nil || norm != WHIPPreset720p30 || !transcode || video720 == nil {
		t.Fatalf("BuildWHIPVideoOptions(720p30): got norm=%q transcode=%v video=%v err=%v", norm, transcode, video720, err)
	}
	if video720.GetSource() != lkproto.TrackSource_SCREEN_SHARE || video720.GetPreset() != lkproto.IngressVideoEncodingPreset_H264_720P_30FPS_3_LAYERS {
		t.Fatalf("unexpected 720p30 video options: %+v", video720)
	}

	norm, transcode, video1080, err := BuildWHIPVideoOptions("1080p60")
	if err != nil || norm != WHIPPreset1080p60 || !transcode || video1080 == nil {
		t.Fatalf("BuildWHIPVideoOptions(1080p60): got norm=%q transcode=%v video=%v err=%v", norm, transcode, video1080, err)
	}
	opts := video1080.GetOptions()
	if video1080.GetSource() != lkproto.TrackSource_SCREEN_SHARE || opts == nil || opts.GetVideoCodec() != lkproto.VideoCodec_H264_BASELINE || opts.GetFrameRate() != 60 {
		t.Fatalf("unexpected 1080p60 video options: %+v", video1080)
	}
	layers := opts.GetLayers()
	if len(layers) != 3 ||
		layers[0].GetWidth() != 1920 || layers[0].GetHeight() != 1080 ||
		layers[1].GetWidth() != 960 || layers[1].GetHeight() != 540 ||
		layers[2].GetWidth() != 480 || layers[2].GetHeight() != 270 {
		t.Fatalf("unexpected 1080p60 simulcast layers: %+v", layers)
	}

	if _, _, _, err := BuildWHIPVideoOptions("4k120"); !errors.Is(err, ErrInvalidWHIPPreset) || !errors.Is(err, ErrInvalidIngressRequest) {
		t.Fatalf("expected ErrInvalidWHIPPreset for unsupported preset, got %v", err)
	}

	var gotReq lkproto.CreateIngressRequest
	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		if r.URL.Path != "/twirp/livekit.Ingress/CreateIngress" {
			t.Fatalf("unexpected path: %s", r.URL.Path)
		}
		decodeProtoBody(t, r, &gotReq)
		writeProtoResponse(t, w, &lkproto.IngressInfo{
			IngressId:           "IN_whip_1",
			Name:                gotReq.GetName(),
			StreamKey:           streamKey,
			Url:                 "http://ingress:8080/w",
			InputType:           gotReq.GetInputType(),
			RoomName:            gotReq.GetRoomName(),
			ParticipantIdentity: gotReq.GetParticipantIdentity(),
			State:               &lkproto.IngressState{Status: lkproto.IngressState_ENDPOINT_INACTIVE},
		})
	}))
	defer srv.Close()

	mgr, err := NewTwirpRoomManager(srv.URL, apiKey, apiSecret, WithRetryBaseDelay(0))
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}

	res, err := mgr.CreateIngressWithSecret(context.Background(), CreateIngressRequest{
		InputType:           "WHIP_INPUT",
		Name:                "OBS Stream",
		RoomName:            "mumbo-stage",
		ParticipantIdentity: "whip-alice",
		EnableTranscoding:   &transcode,
		Video:               video1080,
	})
	if err != nil {
		t.Fatalf("CreateIngressWithSecret: %v", err)
	}
	if res.StreamKey != streamKey || !res.HasStreamKey || res.IngressID != "IN_whip_1" {
		t.Fatalf("unexpected IngressCreationResult: %+v", res)
	}
	if gotReq.GetInputType() != lkproto.IngressInput_WHIP_INPUT || gotReq.GetVideo().GetOptions().GetFrameRate() != 60 {
		t.Fatalf("unexpected wire request: %+v", &gotReq)
	}
	// StreamKey carries json:"-" and must NEVER serialize.
	rawJSON, err := json.Marshal(res)
	if err != nil {
		t.Fatalf("marshal IngressCreationResult: %v", err)
	}
	if strings.Contains(string(rawJSON), streamKey) || strings.Contains(string(rawJSON), `"stream_key"`) {
		t.Fatalf("IngressCreationResult JSON leaked stream key: %s", rawJSON)
	}
}
