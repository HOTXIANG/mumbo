package livekit

import (
	"bytes"
	"context"
	"errors"
	"fmt"
	"io"
	"log/slog"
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

func TestTwirpRoomManagerPerformRpcAndOSSMoveFallback(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)

	var (
		moveCalls atomic.Int32
		rpcCalls  atomic.Int32
	)

	srv := httptest.NewServer(http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		hdr := r.Header.Get("Authorization")
		if !strings.HasPrefix(hdr, "Bearer ") {
			t.Fatalf("missing Bearer auth header on %s", r.URL.Path)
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

		writeTwirpErr := func(code twirp.ErrorCode, msg string) {
			w.Header().Set("Content-Type", "application/json")
			w.WriteHeader(twirp.ServerHTTPStatusFromErrorCode(code))
			_, _ = w.Write([]byte(`{"code":"` + string(code) + `","msg":"` + msg + `"}`))
		}

		switch r.URL.Path {
		case "/twirp/livekit.RoomService/MoveParticipant":
			moveCalls.Add(1)
			// Simulate OSS livekit-server v1.14.1 returning plain errors.New("not implemented").
			writeTwirpErr(twirp.Internal, "not implemented")

		case "/twirp/livekit.RoomService/PerformRpc":
			rpcCalls.Add(1)
			if claims.Video == nil || !claims.Video.RoomAdmin || claims.Video.Room != "mumbo-root" {
				t.Fatalf("PerformRpc missing roomAdmin/room grant: %+v", claims.Video)
			}
			var req lkproto.PerformRpcRequest
			if err := proto.Unmarshal(body, &req); err != nil {
				t.Fatalf("unmarshal PerformRpcRequest: %v", err)
			}
			if req.Method != ChannelSwitchRPCMethod {
				t.Fatalf("unexpected method: %q", req.Method)
			}
			if req.ResponseTimeoutMs == 0 {
				t.Fatalf("expected non-zero default response_timeout_ms")
			}

			switch req.DestinationIdentity {
			case "alice":
				raw, err := proto.Marshal(&lkproto.PerformRpcResponse{Payload: `{"accepted":true,"request_id":"req-1"}`})
				if err != nil {
					t.Fatalf("marshal response: %v", err)
				}
				w.Header().Set("Content-Type", "application/protobuf")
				w.WriteHeader(http.StatusOK)
				_, _ = w.Write(raw)
			case "offline":
				writeTwirpErr(twirp.NotFound, "participant not found")
			case "slow":
				writeTwirpErr(twirp.DeadlineExceeded, "response timeout")
			case "slow-msg":
				writeTwirpErr(twirp.Internal, "twirp error: response timeout waiting for peer")
			case "unimpl":
				writeTwirpErr(twirp.Unimplemented, "rpc unavailable")
			case "fail-with-secret":
				writeTwirpErr(twirp.Unavailable, "sfu overloaded")
			default:
				t.Fatalf("unexpected destination: %q", req.DestinationIdentity)
			}

		default:
			t.Fatalf("unexpected path: %s", r.URL.Path)
		}
	}))
	defer srv.Close()

	mgr, err := NewTwirpRoomManager(srv.URL, apiKey, apiSecret, WithMaxAttempts(3), WithRetryBaseDelay(time.Millisecond))
	if err != nil {
		t.Fatalf("NewTwirpRoomManager: %v", err)
	}
	ctx := context.Background()

	// MoveParticipant maps OSS plain "not implemented" message to ErrUnsupportedRPC without retrying.
	if err := mgr.MoveParticipant(ctx, "mumbo-root", "alice", "mumbo-team"); !errors.Is(err, ErrUnsupportedRPC) {
		t.Fatalf("expected ErrUnsupportedRPC for OSS 'not implemented', got %v", err)
	}
	if got := moveCalls.Load(); got != 1 {
		t.Fatalf("expected exactly 1 MoveParticipant attempt on OSS 'not implemented', got %d", got)
	}

	// PerformRpc success with default timeout (0 -> DefaultRPCTimeoutMs).
	resp, err := mgr.PerformRpc(ctx, "mumbo-root", "alice", ChannelSwitchRPCMethod, `{"token":"secret-jwt"}`, 0)
	if err != nil {
		t.Fatalf("PerformRpc success: %v", err)
	}
	if !strings.Contains(resp, `"accepted":true`) {
		t.Fatalf("unexpected response payload: %q", resp)
	}

	// Target offline -> ErrParticipantNotFound (no retry).
	before := rpcCalls.Load()
	if _, err := mgr.PerformRpc(ctx, "mumbo-root", "offline", ChannelSwitchRPCMethod, `{}`, 1000); !errors.Is(err, ErrParticipantNotFound) {
		t.Fatalf("expected ErrParticipantNotFound, got %v", err)
	}
	if got := rpcCalls.Load() - before; got != 1 {
		t.Fatalf("expected 1 attempt on NotFound, got %d", got)
	}

	// Timeout -> ErrRPCTimeout (no retry).
	before = rpcCalls.Load()
	if _, err := mgr.PerformRpc(ctx, "mumbo-root", "slow", ChannelSwitchRPCMethod, `{}`, 500); !errors.Is(err, ErrRPCTimeout) {
		t.Fatalf("expected ErrRPCTimeout, got %v", err)
	}
	if got := rpcCalls.Load() - before; got != 1 {
		t.Fatalf("expected 1 attempt on DeadlineExceeded, got %d", got)
	}

	if _, err := mgr.PerformRpc(ctx, "mumbo-root", "slow-msg", ChannelSwitchRPCMethod, `{}`, 500); !errors.Is(err, ErrRPCTimeout) {
		t.Fatalf("expected ErrRPCTimeout for timeout message, got %v", err)
	}

	// Unimplemented -> ErrUnsupportedRPC.
	if _, err := mgr.PerformRpc(ctx, "mumbo-root", "unimpl", ChannelSwitchRPCMethod, `{}`, 500); !errors.Is(err, ErrUnsupportedRPC) {
		t.Fatalf("expected ErrUnsupportedRPC, got %v", err)
	}

	// Errors must never leak payload/token or retry non-idempotent RPCs.
	const sentinelToken = "eyJhbGciOiJIUzI1NiJ9.super-secret-jwt-payload.signature"
	before = rpcCalls.Load()
	_, err = mgr.PerformRpc(ctx, "mumbo-root", "fail-with-secret", ChannelSwitchRPCMethod, `{"token":"`+sentinelToken+`"}`, 500)
	if err == nil {
		t.Fatal("expected error from fail-with-secret")
	}
	if strings.Contains(err.Error(), sentinelToken) {
		t.Fatalf("error leaked raw token: %v", err)
	}
	if got := rpcCalls.Load() - before; got != 1 {
		t.Fatalf("expected single attempt (no duplicate retry) on PerformRpc failure, got %d", got)
	}

	// Context already expired -> ErrRPCTimeout without network call.
	expiredCtx, cancel := context.WithDeadline(ctx, time.Now().Add(-time.Second))
	defer cancel()
	before = rpcCalls.Load()
	if _, err := mgr.PerformRpc(expiredCtx, "mumbo-root", "alice", ChannelSwitchRPCMethod, `{}`, 500); !errors.Is(err, ErrRPCTimeout) {
		t.Fatalf("expected ErrRPCTimeout for expired context, got %v", err)
	}
	if rpcCalls.Load() != before {
		t.Fatal("expected no HTTP call when context is already expired")
	}

	// Input guards & payload size limit.
	if _, err := mgr.PerformRpc(ctx, "", "alice", ChannelSwitchRPCMethod, `{}`, 500); !errors.Is(err, ErrInvalidRPCRequest) {
		t.Fatalf("expected ErrInvalidRPCRequest for empty room, got %v", err)
	}
	if _, err := mgr.PerformRpc(ctx, "mumbo-root", "", ChannelSwitchRPCMethod, `{}`, 500); !errors.Is(err, ErrInvalidRPCRequest) {
		t.Fatalf("expected ErrInvalidRPCRequest for empty identity, got %v", err)
	}
	if _, err := mgr.PerformRpc(ctx, "mumbo-root", "alice", "", `{}`, 500); !errors.Is(err, ErrInvalidRPCRequest) {
		t.Fatalf("expected ErrInvalidRPCRequest for empty method, got %v", err)
	}
	oversized := strings.Repeat("a", MaxRPCPayloadBytes+1)
	if _, err := mgr.PerformRpc(ctx, "mumbo-root", "alice", ChannelSwitchRPCMethod, oversized, 500); !errors.Is(err, ErrInvalidRPCRequest) {
		t.Fatalf("expected ErrInvalidRPCRequest for oversized payload, got %v", err)
	}
}

func TestMintJoinTokenWithTTLAndPayloadRedaction(t *testing.T) {
	const (
		apiKey    = "devkey"
		apiSecret = "super-secret-dev-key-at-least-32-bytes"
	)
	minter, err := NewMinter(apiKey, apiSecret, 2*time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}

	// Reject non-positive or >60s TTL.
	if _, err := minter.MintJoinTokenWithTTL(TokenRequest{Identity: "alice", RoomName: "mumbo-team"}, 0); !errors.Is(err, ErrInvalidChannelSwitchTTL) {
		t.Fatalf("expected ErrInvalidChannelSwitchTTL for 0, got %v", err)
	}
	if _, err := minter.MintJoinTokenWithTTL(TokenRequest{Identity: "alice", RoomName: "mumbo-team"}, 61*time.Second); !errors.Is(err, ErrInvalidChannelSwitchTTL) {
		t.Fatalf("expected ErrInvalidChannelSwitchTTL for 61s, got %v", err)
	}

	// Reject privileged flags on short-lived channel switch tokens.
	for _, tc := range []TokenRequest{
		{Identity: "alice", RoomName: "mumbo-team", Hidden: true},
		{Identity: "alice", RoomName: "mumbo-team", Agent: true},
		{Identity: "alice", RoomName: "mumbo-team", Recorder: true},
	} {
		if _, err := minter.MintJoinTokenWithTTL(tc, 45*time.Second); !errors.Is(err, ErrPrivilegedChannelSwitchToken) {
			t.Fatalf("expected ErrPrivilegedChannelSwitchToken for %+v, got %v", tc, err)
		}
	}

	res, err := minter.MintJoinTokenWithTTL(TokenRequest{
		Identity:    "alice",
		DisplayName: "Alice",
		RoomName:    "mumbo-team",
	}, 45*time.Second)
	if err != nil {
		t.Fatalf("MintJoinTokenWithTTL: %v", err)
	}

	verifier, err := auth.ParseAPIToken(res.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	stdClaims, claims, err := verifier.Verify(apiSecret)
	if err != nil {
		t.Fatalf("Verify: %v", err)
	}
	if claims.Video == nil || !claims.Video.RoomJoin || claims.Video.Room != "mumbo-team" {
		t.Fatalf("unexpected video grant: %+v", claims.Video)
	}
	if claims.Video.Hidden || claims.Video.Agent || claims.Video.Recorder {
		t.Fatalf("channel switch token must not grant privileged flags: %+v", claims.Video)
	}
	lifetime := stdClaims.ExpiresAt.Sub(stdClaims.NotBefore.Time)
	if lifetime != 45*time.Second {
		t.Fatalf("expected 45s JWT lifetime, got %s", lifetime)
	}

	// Verify String() and slog LogValue() never leak raw JWT token.
	payload := ChannelSwitchPayload{
		RequestID:       "sw_123",
		SourceRoom:      "mumbo-root",
		TargetChannelID: "team",
		TargetRoomName:  "mumbo-team",
		URL:             "ws://localhost:7880",
		Token:           res.Token,
		IssuedAt:        res.ExpiresAt.Add(-45 * time.Second),
		ExpiresAt:       res.ExpiresAt,
	}
	if strings.Contains(fmt.Sprintf("%v", payload), res.Token) {
		t.Fatal("ChannelSwitchPayload.String leaked raw JWT")
	}
	if strings.Contains(fmt.Sprintf("%+v", payload), res.Token) {
		t.Fatal("ChannelSwitchPayload formatted with plus-v leaked raw JWT")
	}
	var logBuf bytes.Buffer
	logger := slog.New(slog.NewJSONHandler(&logBuf, nil))
	logger.Info("switch", "payload", payload)
	if strings.Contains(logBuf.String(), res.Token) {
		t.Fatalf("slog output leaked raw JWT: %s", logBuf.String())
	}
}
