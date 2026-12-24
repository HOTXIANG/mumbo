package livekit

import (
	"bytes"
	"context"
	"errors"
	"io"
	"net/http"
	"net/http/httptest"
	"slices"
	"strings"
	"sync"
	"sync/atomic"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"
	"github.com/twitchtv/twirp"
	"google.golang.org/protobuf/proto"
)

func TestTwirpRoomManagerSendData(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	var (
		mu             sync.Mutex
		capturedReqs   []*lkproto.SendDataRequest
		retryAttempts  atomic.Int32
		serverHitCount atomic.Int32
	)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		serverHitCount.Add(1)
		if r.URL.Path != "/twirp/livekit.RoomService/SendData" {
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
		var req lkproto.SendDataRequest
		if err := proto.Unmarshal(body, &req); err != nil {
			t.Fatalf("unmarshal SendDataRequest: %v", err)
		}
		if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room != req.GetRoom() {
			t.Fatalf("expected RoomAdmin grant for room %q, got %+v", req.GetRoom(), claims.Video)
		}
		if len(req.GetNonce()) != DataNonceSize {
			t.Fatalf("expected %d-byte nonce, got %d bytes", DataNonceSize, len(req.GetNonce()))
		}

		mu.Lock()
		capturedReqs = append(capturedReqs, proto.Clone(&req).(*lkproto.SendDataRequest))
		mu.Unlock()

		switch req.GetRoom() {
		case "mumbo-missing":
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(http.StatusNotFound)
			_, _ = w.Write([]byte(`{"code":"not_found","msg":"room not found"}`))
			return
		case "mumbo-retry":
			if retryAttempts.Add(1) == 1 {
				w.Header().Set("Content-Type", "application/json")
				w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(twirp.Unavailable))
				_, _ = w.Write([]byte(`{"code":"unavailable","msg":"temporary"}`))
				return
			}
		}

		raw, err := proto.Marshal(&lkproto.SendDataResponse{})
		if err != nil {
			t.Fatalf("marshal SendDataResponse: %v", err)
		}
		w.Header().Set("Content-Type", "application/protobuf")
		w.WriteHeader(http.StatusOK)
		_, _ = w.Write(raw)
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

	// Reliable targeted send with deduplicated destinations and trimmed topic.
	payload := []byte(`{"version":1,"body":"hello"}`)
	if err := mgr.SendData(
		ctx,
		" mumbo-root ",
		payload,
		lkproto.DataPacket_RELIABLE,
		" "+TopicTextChat+" ",
		[]string{" alice ", "bob", "alice"},
	); err != nil {
		t.Fatalf("SendData reliable: %v", err)
	}

	// Lossy broadcast with empty topic (omitted on wire).
	if err := mgr.SendData(
		ctx,
		"mumbo-root",
		[]byte{0x01, 0x02, 0x03},
		lkproto.DataPacket_LOSSY,
		"   ",
		nil,
	); err != nil {
		t.Fatalf("SendData lossy: %v", err)
	}

	// Transient retry must reuse the exact same 16-byte nonce.
	if err := mgr.SendData(
		ctx,
		"mumbo-retry",
		[]byte("retry-me"),
		lkproto.DataPacket_RELIABLE,
		TopicBytesPreset,
		nil,
	); err != nil {
		t.Fatalf("SendData retry: %v", err)
	}

	// NotFound maps to ErrRoomNotFound.
	if err := mgr.SendData(
		ctx,
		"mumbo-missing",
		[]byte("hi"),
		lkproto.DataPacket_RELIABLE,
		TopicTextChat,
		nil,
	); !errors.Is(err, ErrRoomNotFound) {
		t.Fatalf("expected ErrRoomNotFound, got %v", err)
	}

	mu.Lock()
	defer mu.Unlock()
	if len(capturedReqs) != 5 {
		t.Fatalf("expected 5 captured requests, got %d", len(capturedReqs))
	}

	first := capturedReqs[0]
	if first.GetRoom() != "mumbo-root" || first.GetTopic() != TopicTextChat || first.GetKind() != lkproto.DataPacket_RELIABLE {
		t.Fatalf("unexpected first request: %+v", first)
	}
	if !bytes.Equal(first.GetData(), payload) {
		t.Fatalf("unexpected payload: %q", first.GetData())
	}
	if !slices.Equal(first.GetDestinationIdentities(), []string{"alice", "bob"}) {
		t.Fatalf("unexpected destinations: %v", first.GetDestinationIdentities())
	}

	second := capturedReqs[1]
	if second.Topic != nil || second.GetKind() != lkproto.DataPacket_LOSSY || len(second.GetDestinationIdentities()) != 0 {
		t.Fatalf("unexpected second request: %+v", second)
	}
	if bytes.Equal(first.GetNonce(), second.GetNonce()) {
		t.Fatal("distinct SendData calls must generate distinct nonces")
	}

	retry1, retry2 := capturedReqs[2], capturedReqs[3]
	if !bytes.Equal(retry1.GetNonce(), retry2.GetNonce()) {
		t.Fatalf("retried SendData must preserve identical 16-byte nonce: %x vs %x", retry1.GetNonce(), retry2.GetNonce())
	}

	// Validation errors fail fast without calling the server.
	hitsBeforeValidation := serverHitCount.Load()
	cases := []struct {
		name  string
		room  string
		data  []byte
		kind  lkproto.DataPacket_Kind
		topic string
		dests []string
		errIs error
	}{
		{"empty room", "  ", []byte("x"), lkproto.DataPacket_RELIABLE, TopicTextChat, nil, ErrInvalidSendDataRequest},
		{"empty data", "mumbo-root", nil, lkproto.DataPacket_RELIABLE, TopicTextChat, nil, ErrInvalidSendDataRequest},
		{"oversized data", "mumbo-root", make([]byte, MaxSendDataBytes+1), lkproto.DataPacket_RELIABLE, TopicTextChat, nil, ErrInvalidSendDataRequest},
		{"invalid kind", "mumbo-root", []byte("x"), lkproto.DataPacket_Kind(99), TopicTextChat, nil, ErrInvalidSendDataRequest},
		{"reserved lk.rpc topic", "mumbo-root", []byte("x"), lkproto.DataPacket_RELIABLE, "lk.rpc_request", nil, ErrInvalidSendDataRequest},
		{"oversized topic", "mumbo-root", []byte("x"), lkproto.DataPacket_RELIABLE, strings.Repeat("a", MaxTopicBytes+1), nil, ErrInvalidSendDataRequest},
		{"blank destination", "mumbo-root", []byte("x"), lkproto.DataPacket_RELIABLE, TopicTextChat, []string{"alice", " "}, ErrInvalidSendDataRequest},
	}
	for _, tc := range cases {
		err := mgr.SendData(ctx, tc.room, tc.data, tc.kind, tc.topic, tc.dests)
		if !errors.Is(err, tc.errIs) {
			t.Errorf("%s: want %v, got %v", tc.name, tc.errIs, err)
		}
	}
	if serverHitCount.Load() != hitsBeforeValidation {
		t.Fatalf("validation errors must not hit server: before=%d after=%d", hitsBeforeValidation, serverHitCount.Load())
	}
}
