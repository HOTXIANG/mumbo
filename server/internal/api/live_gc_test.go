package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type gcFakeIngressManager struct {
	mu           sync.Mutex
	items        map[string]livekit.IngressSnapshot
	deleted      []string
	deleteErrors map[string]error
}

func newGCFakeIngressManager(initial ...livekit.IngressSnapshot) *gcFakeIngressManager {
	m := &gcFakeIngressManager{
		items:        make(map[string]livekit.IngressSnapshot),
		deleteErrors: make(map[string]error),
	}
	for _, it := range initial {
		m.items[it.IngressID] = it
	}
	return m
}

func (f *gcFakeIngressManager) CreateIngress(_ context.Context, req livekit.CreateIngressRequest) (*livekit.IngressSnapshot, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	snap := livekit.IngressSnapshot{
		IngressID:           "IN_created",
		Name:                req.Name,
		InputType:           req.InputType,
		RoomName:            req.RoomName,
		ParticipantIdentity: req.ParticipantIdentity,
		Enabled:             true,
		HasStreamKey:        true,
		Status:              "ENDPOINT_INACTIVE",
	}
	f.items[snap.IngressID] = snap
	return &snap, nil
}

func (f *gcFakeIngressManager) ListIngress(_ context.Context, roomName string) ([]livekit.IngressSnapshot, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]livekit.IngressSnapshot, 0, len(f.items))
	for _, it := range f.items {
		if roomName != "" && it.RoomName != roomName {
			continue
		}
		out = append(out, it)
	}
	return out, nil
}

func (f *gcFakeIngressManager) DeleteIngress(_ context.Context, ingressID string) (*livekit.IngressSnapshot, error) {
	f.mu.Lock()
	defer f.mu.Unlock()
	if err, ok := f.deleteErrors[ingressID]; ok {
		return nil, err
	}
	it, ok := f.items[ingressID]
	if !ok {
		return nil, livekit.ErrIngressNotFound
	}
	delete(f.items, ingressID)
	f.deleted = append(f.deleted, ingressID)
	return &it, nil
}

func (f *gcFakeIngressManager) deletedIDs() []string {
	f.mu.Lock()
	defer f.mu.Unlock()
	out := make([]string, len(f.deleted))
	copy(out, f.deleted)
	return out
}

func TestWHIPReaper_DeterministicClockReapsIdleAndProtectsPublishing(t *testing.T) {
	now := time.Date(2026, 12, 25, 17, 0, 0, 0, time.UTC)
	store := channel.NewStore()
	stageCh, err := store.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Stage"})
	if err != nil {
		t.Fatalf("create channel: %v", err)
	}
	tracker := presence.NewTracker()
	tracker.SetClock(func() time.Time { return now })
	hub := NewPublicEventHub(64)
	tracker.AddLiveStreamListener(hub.PublishLiveStreamChange)
	eventLog := events.NewLog(64)
	reg := NewLiveSessionRegistry()

	exp := now.Add(30 * time.Minute)
	reg.commitReservation(whipSession{
		IngressID:           "IN_idle",
		ChannelID:           stageCh.ID,
		RoomName:            stageCh.RoomName(),
		ParticipantIdentity: "whip-idle",
		OwnerIdentity:       "alice",
		Title:               "Never Started",
		Preset:              "bypass",
		HasStreamKey:        true,
		Status:              liveStreamStatusPending,
		CreatedAt:           now,
		UpdatedAt:           now,
		IdleExpiresAt:       &exp,
	})
	reg.commitReservation(whipSession{
		IngressID:           "IN_live",
		ChannelID:           stageCh.ID,
		RoomName:            stageCh.RoomName(),
		ParticipantIdentity: "whip-live",
		OwnerIdentity:       "bob",
		Title:               "Live Broadcast",
		Preset:              "720p30",
		HasStreamKey:        true,
		Status:              liveStreamStatusPending,
		CreatedAt:           now,
		UpdatedAt:           now,
		IdleExpiresAt:       &exp,
	})
	reg.commitReservation(whipSession{
		IngressID:           "IN_err",
		ChannelID:           stageCh.ID,
		RoomName:            stageCh.RoomName(),
		ParticipantIdentity: "whip-err",
		OwnerIdentity:       "carol",
		Title:               "Broken Stream",
		Preset:              "bypass",
		HasStreamKey:        true,
		Status:              liveStreamStatusPending,
		CreatedAt:           now,
		UpdatedAt:           now,
		IdleExpiresAt:       &exp,
	})
	reg.commitReservation(whipSession{
		IngressID:           "IN_gone",
		ChannelID:           stageCh.ID,
		RoomName:            stageCh.RoomName(),
		ParticipantIdentity: "whip-gone",
		OwnerIdentity:       "dave",
		Status:              liveStreamStatusPending,
		CreatedAt:           now,
		UpdatedAt:           now,
		IdleExpiresAt:       &exp,
	})

	// Mark IN_live as active publishing and IN_err as ENDPOINT_ERROR in presence tracker.
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event: "ingress_started",
		Room:  presence.WebhookRoom{Name: stageCh.RoomName()},
		Ingress: &presence.WebhookIngressInfo{
			IngressID:           "IN_live",
			RoomName:            stageCh.RoomName(),
			InputType:           "WHIP_INPUT",
			ParticipantIdentity: "whip-live",
		},
	}, func(string) string { return stageCh.ID })
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event: "ingress_state_changed",
		Room:  presence.WebhookRoom{Name: stageCh.RoomName()},
		Ingress: &presence.WebhookIngressInfo{
			IngressID:           "IN_err",
			RoomName:            stageCh.RoomName(),
			InputType:           "WHIP_INPUT",
			ParticipantIdentity: "whip-err",
			Status:              "ENDPOINT_ERROR",
		},
	}, func(string) string { return stageCh.ID })

	fakeIngress := newGCFakeIngressManager(
		livekit.IngressSnapshot{
			IngressID:           "IN_idle",
			InputType:           "WHIP_INPUT",
			RoomName:            stageCh.RoomName(),
			ParticipantIdentity: "whip-idle",
			Status:              "ENDPOINT_INACTIVE",
		},
		livekit.IngressSnapshot{
			IngressID:           "IN_live",
			InputType:           "WHIP_INPUT",
			RoomName:            stageCh.RoomName(),
			ParticipantIdentity: "whip-live",
			Status:              "ENDPOINT_PUBLISHING",
		},
		livekit.IngressSnapshot{
			IngressID:           "IN_err",
			InputType:           "WHIP_INPUT",
			RoomName:            stageCh.RoomName(),
			ParticipantIdentity: "whip-err",
			Status:              "ENDPOINT_ERROR",
		},
		livekit.IngressSnapshot{
			IngressID:           "IN_orphan_remote",
			InputType:           "WHIP_INPUT",
			RoomName:            stageCh.RoomName(),
			ParticipantIdentity: "whip-orphan",
			Status:              "ENDPOINT_INACTIVE",
		},
		livekit.IngressSnapshot{
			IngressID:           "IN_rtmp_keep",
			InputType:           "RTMP_INPUT",
			RoomName:            stageCh.RoomName(),
			ParticipantIdentity: "rtmp-studio",
			Status:              "ENDPOINT_INACTIVE",
		},
	)
	// IN_gone returns ErrIngressNotFound — reaper must tolerate and clean local state.
	fakeIngress.deleteErrors["IN_gone"] = livekit.ErrIngressNotFound

	_, _, sub := hub.subscribeWithReplay(0, 32, []string{PublicEventLiveStreamEnded})
	defer sub.close()

	reaper := NewWHIPReaper(WHIPReaperOptions{
		LiveSessions: reg,
		Presence:     tracker,
		Ingress:      fakeIngress,
		Channels:     store,
		PublicEvents: hub,
		EventLog:     eventLog,
		IdleTTL:      30 * time.Minute,
		Now:          func() time.Time { return now },
	})

	// Before TTL expires, nothing is reaped (orphan remote is recorded as firstSeenIdle).
	if got := reaper.Sweep(context.Background()); got != 0 {
		t.Fatalf("expected 0 reaped before TTL, got %d", got)
	}

	// Advance 29m59s — still inside TTL.
	now = now.Add(29*time.Minute + 59*time.Second)
	if got := reaper.Sweep(context.Background()); got != 0 {
		t.Fatalf("expected 0 reaped at 29m59s, got %d", got)
	}

	// Advance 1s -> hits 30m TTL. Expect IN_idle, IN_err, IN_gone, and IN_orphan_remote reaped.
	// IN_live (ENDPOINT_PUBLISHING) and IN_rtmp_keep (RTMP_INPUT) MUST survive.
	now = now.Add(1 * time.Second)
	reaped := reaper.Sweep(context.Background())
	if reaped != 4 {
		t.Fatalf("expected 4 reaped at TTL boundary, got %d (deleted=%v)", reaped, fakeIngress.deletedIDs())
	}

	if _, ok := reg.get("IN_live"); !ok {
		t.Fatal("active ENDPOINT_PUBLISHING session IN_live must never be reaped")
	}
	if _, ok := reg.get("IN_idle"); ok {
		t.Fatal("idle session IN_idle should have been removed from registry")
	}
	if _, ok := reg.get("IN_err"); ok {
		t.Fatal("stale error session IN_err should have been removed from registry")
	}
	if _, ok := reg.get("IN_gone"); ok {
		t.Fatal("missing session IN_gone should have been cleaned from registry")
	}

	fakeIngress.mu.Lock()
	_, rtmpExists := fakeIngress.items["IN_rtmp_keep"]
	_, liveExists := fakeIngress.items["IN_live"]
	_, orphanExists := fakeIngress.items["IN_orphan_remote"]
	fakeIngress.mu.Unlock()
	if !rtmpExists || !liveExists || orphanExists {
		t.Fatalf("unexpected remote items state: rtmp=%v live=%v orphan=%v", rtmpExists, liveExists, orphanExists)
	}

	// Verify live_stream_ended SSE frames emitted for all 4 reaped streams without secrets.
	endedIDs := make(map[string]bool)
	for range 4 {
		select {
		case ev := <-sub.events:
			if ev.Type != PublicEventLiveStreamEnded || ev.LiveStream == nil {
				t.Fatalf("unexpected SSE event: %+v", ev)
			}
			raw, _ := json.Marshal(ev)
			if strings.Contains(string(raw), `"stream_key"`) || strings.Contains(string(raw), `"whip_url"`) {
				t.Fatalf("secret leaked in reaped SSE event: %s", string(raw))
			}
			endedIDs[ev.LiveStream.IngressID] = true
		case <-time.After(time.Second):
			t.Fatalf("timed out waiting for live_stream_ended SSE events (got %v)", endedIDs)
		}
	}
	for _, wantID := range []string{"IN_idle", "IN_err", "IN_gone", "IN_orphan_remote"} {
		if !endedIDs[wantID] {
			t.Fatalf("missing live_stream_ended SSE for %s (got %v)", wantID, endedIDs)
		}
	}

	// Verify redacted event log entries recorded.
	reapedLogCount := 0
	for _, rec := range eventLog.List("whip_ingress_reaped", 0) {
		reapedLogCount++
		raw, _ := json.Marshal(rec)
		if strings.Contains(string(raw), `"stream_key"`) || strings.Contains(string(raw), `"whip_url"`) {
			t.Fatalf("secret leaked in whip_ingress_reaped event log: %s", string(raw))
		}
	}
	if reapedLogCount != 4 {
		t.Fatalf("expected 4 whip_ingress_reaped log entries, got %d", reapedLogCount)
	}

	// Verify clean Run/cancel shutdown.
	ctx, cancel := context.WithCancel(context.Background())
	done := make(chan struct{})
	go func() {
		defer close(done)
		reaper.Run(ctx)
	}()
	cancel()
	select {
	case <-done:
	case <-time.After(time.Second):
		t.Fatal("WHIPReaper.Run did not exit promptly after context cancel")
	}
}

func TestAdminListLive_SharedAndDedicatedListeners(t *testing.T) {
	const adminToken = "test-admin-bootstrap-token-485"
	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Admin Live Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		AdminEnabled:        true,
		AdminBootstrapToken: adminToken,
	}
	store := channel.NewStore()
	chA, err := store.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Alpha"})
	if err != nil {
		t.Fatalf("create chA: %v", err)
	}
	chB, err := store.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Beta"})
	if err != nil {
		t.Fatalf("create chB: %v", err)
	}

	now := time.Date(2026, 12, 25, 18, 0, 0, 0, time.UTC)
	tracker := presence.NewTracker()
	tracker.SetClock(func() time.Time { return now })
	reg := NewLiveSessionRegistry()
	reg.commitReservation(whipSession{
		IngressID:           "IN_alpha_pending",
		ChannelID:           chA.ID,
		RoomName:            chA.RoomName(),
		ParticipantIdentity: "whip-alpha",
		OwnerIdentity:       "alice",
		Title:               "Alpha Pending",
		Preset:              "720p30",
		EnableTranscoding:   true,
		HasStreamKey:        true,
		Status:              liveStreamStatusPending,
		CreatedAt:           now,
		UpdatedAt:           now,
	})
	tracker.HandleWebhookEvent(presence.WebhookEvent{
		Event:       "track_published",
		Room:        presence.WebhookRoom{Name: chB.RoomName()},
		Participant: presence.WebhookParticipant{Identity: "bob"},
		Track:       presence.WebhookTrack{SID: "TR_beta", Type: "VIDEO", Source: "SCREEN_SHARE"},
	}, func(rn string) string {
		if ch, ok := store.GetByRoomName(rn); ok {
			return ch.ID
		}
		return ""
	})

	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	adminSvc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: adminToken,
		CookiePath:     adminauth.DefaultCookiePath,
	})
	if err != nil {
		t.Fatalf("adminauth.NewService: %v", err)
	}

	sharedHandler := NewHandlerWithOptions(cfg, store, minter, minter, nil,
		WithAdminService(adminSvc),
		WithSharedAdminRoutes(true),
		WithPresenceTracker(tracker),
		WithLiveSessionRegistry(reg),
	)
	dedicatedHandler := NewAdminHandlerWithOptions(cfg, adminSvc, nil,
		WithChannelStore(store),
		WithPresenceTracker(tracker),
		WithLiveSessionRegistry(reg),
	)

	for _, tc := range []struct {
		name string
		h    http.Handler
	}{
		{"shared", sharedHandler},
		{"dedicated", dedicatedHandler},
	} {
		t.Run(tc.name, func(t *testing.T) {
			// Unauthenticated must return 401.
			unauthReq := httptest.NewRequest(http.MethodGet, "/api/v1/admin/live", nil)
			unauthRec := httptest.NewRecorder()
			tc.h.ServeHTTP(unauthRec, unauthReq)
			if unauthRec.Code != http.StatusUnauthorized {
				t.Fatalf("want 401 without auth, got %d", unauthRec.Code)
			}

			// Authenticated unfiltered returns both pending WHIP and active screen share.
			req := httptest.NewRequest(http.MethodGet, "/api/v1/admin/live", nil)
			req.Header.Set("Authorization", "Bearer "+adminToken)
			rec := httptest.NewRecorder()
			tc.h.ServeHTTP(rec, req)
			if rec.Code != http.StatusOK {
				t.Fatalf("want 200, got %d (%s)", rec.Code, rec.Body.String())
			}
			body := rec.Body.String()
			if strings.Contains(body, `"stream_key"`) || strings.Contains(body, `"whip_url"`) {
				t.Fatalf("admin/live leaked forbidden fields: %s", body)
			}
			var res adminLiveListResponse
			if err := json.Unmarshal(rec.Body.Bytes(), &res); err != nil {
				t.Fatalf("decode admin/live: %v", err)
			}
			if len(res.Items) != 2 {
				t.Fatalf("expected 2 live streams, got %+v", res.Items)
			}

			// Filter by channel_id.
			fReq := httptest.NewRequest(http.MethodGet, "/api/v1/admin/live?channel_id="+chA.ID, nil)
			fReq.Header.Set("Authorization", "Bearer "+adminToken)
			fRec := httptest.NewRecorder()
			tc.h.ServeHTTP(fRec, fReq)
			if fRec.Code != http.StatusOK {
				t.Fatalf("filter channel_id want 200, got %d", fRec.Code)
			}
			var fRes adminLiveListResponse
			if err := json.Unmarshal(fRec.Body.Bytes(), &fRes); err != nil {
				t.Fatalf("decode filtered: %v", err)
			}
			if len(fRes.Items) != 1 || fRes.Items[0].IngressID != "IN_alpha_pending" {
				t.Fatalf("unexpected channel_id filter result: %+v", fRes.Items)
			}

			// Filter by room_name.
			rReq := httptest.NewRequest(http.MethodGet, "/api/v1/admin/live?room_name="+chB.RoomName(), nil)
			rReq.Header.Set("Authorization", "Bearer "+adminToken)
			rRec := httptest.NewRecorder()
			tc.h.ServeHTTP(rRec, rReq)
			if rRec.Code != http.StatusOK {
				t.Fatalf("filter room_name want 200, got %d", rRec.Code)
			}
			var rRes adminLiveListResponse
			if err := json.Unmarshal(rRec.Body.Bytes(), &rRes); err != nil {
				t.Fatalf("decode room_name filtered: %v", err)
			}
			if len(rRes.Items) != 1 || rRes.Items[0].Source != "screen_share" || rRes.Items[0].TrackSID != "TR_beta" {
				t.Fatalf("unexpected room_name filter result: %+v", rRes.Items)
			}
		})
	}
}
