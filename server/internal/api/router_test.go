package api

import (
	"bytes"
	"context"
	"crypto/sha256"
	"encoding/base64"
	"encoding/json"
	"errors"
	"net/http"
	"net/http/httptest"
	"net/netip"
	"slices"
	"strings"
	"testing"
	"time"

	"github.com/livekit/protocol/auth"
	lkproto "github.com/livekit/protocol/livekit"

	"github.com/mumbo-org/mumbo/server/internal/adminauth"
	mumboauth "github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/presence"
)

type fakeRoomManager struct {
	ensured   []string
	deleted   []string
	ensureErr error
	deleteErr error
}

func (f *fakeRoomManager) EnsureRoom(_ context.Context, roomName string, _ int) error {
	f.ensured = append(f.ensured, roomName)
	return f.ensureErr
}

func (f *fakeRoomManager) DeleteRoom(_ context.Context, roomName string) error {
	f.deleted = append(f.deleted, roomName)
	return f.deleteErr
}

func (f *fakeRoomManager) ListRooms(_ context.Context) ([]livekit.RoomSnapshot, error) {
	return nil, nil
}

func (f *fakeRoomManager) ListParticipants(_ context.Context, _ string) ([]livekit.ParticipantSnapshot, error) {
	return nil, nil
}

func (f *fakeRoomManager) RemoveParticipant(_ context.Context, _, _ string) error {
	return nil
}

func (f *fakeRoomManager) MutePublishedTrack(_ context.Context, _, _, _ string, _ bool) error {
	return nil
}

func (f *fakeRoomManager) UpdateParticipant(_ context.Context, _ livekit.UpdateParticipantRequest) (*livekit.ParticipantSnapshot, error) {
	return nil, nil
}

func (f *fakeRoomManager) MoveParticipant(_ context.Context, _, _, _ string) error {
	return nil
}

func (f *fakeRoomManager) PerformRpc(_ context.Context, _, _, _, _ string, _ uint32) (string, error) {
	return "", nil
}

func (f *fakeRoomManager) UpdateRoomMetadata(_ context.Context, roomName, metadata string) (*livekit.RoomSnapshot, error) {
	return &livekit.RoomSnapshot{Name: roomName, Metadata: metadata}, nil
}

func (f *fakeRoomManager) UpdateSubscriptions(_ context.Context, _, _ string, _ []string, _ bool) error {
	return nil
}

func (f *fakeRoomManager) SendData(_ context.Context, _ string, _ []byte, _ lkproto.DataPacket_Kind, _ string, _ []string) error {
	return nil
}

func signWebhook(t *testing.T, body []byte) string {
	t.Helper()
	sum := sha256.Sum256(body)
	digest := base64.StdEncoding.EncodeToString(sum[:])
	token, err := auth.NewAccessToken(testAPIKey, testAPISecret).
		SetValidFor(5 * time.Minute).
		SetSha256(digest).
		ToJWT()
	if err != nil {
		t.Fatalf("sign webhook token: %v", err)
	}
	return token
}

func postWebhook(t *testing.T, h http.Handler, body []byte) *httptest.ResponseRecorder {
	t.Helper()
	req := httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader(body))
	req.Header.Set("Authorization", signWebhook(t, body))
	req.Header.Set("Content-Type", "application/webhook+json")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

const (
	testAPIKey    = "devkey"
	testAPISecret = "super-secret-dev-key-at-least-32-bytes"
)

func newTestHandler(t *testing.T) http.Handler {
	t.Helper()
	cfg := config.Config{
		ListenAddr:         ":0",
		LiveKitURL:         "ws://localhost:7880",
		LiveKitAPIKey:      testAPIKey,
		LiveKitAPISecret:   testAPISecret,
		ServerName:         "Mumbo Test",
		ServerVersion:      "0.1.0",
		ProtocolVersion:    "1",
		TokenTTL:           time.Hour,
		ShutdownTimeout:    5 * time.Second,
		MCPEnabled:         true,
		MCPPath:            "/mcp",
		MCPAllowDebugTools: true,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	ownerOpts, ownerAuth := newChannelOwnerOptions(t)
	return withChannelOwner(NewHandlerWithOptions(cfg, store, minter, minter, nil, ownerOpts...), ownerAuth)
}

func doJSON(t *testing.T, h http.Handler, method, path string, body any) *httptest.ResponseRecorder {
	t.Helper()
	var reader *bytes.Reader
	if body != nil {
		raw, err := json.Marshal(body)
		if err != nil {
			t.Fatalf("marshal body: %v", err)
		}
		reader = bytes.NewReader(raw)
	} else {
		reader = bytes.NewReader(nil)
	}
	req := httptest.NewRequest(method, path, reader)
	if body != nil {
		req.Header.Set("Content-Type", "application/json")
	}
	if path == "/mcp" {
		asDirectLocalRequest(req)
	}
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	return rec
}

func TestHealthAndServerInfo(t *testing.T) {
	h := newTestHandler(t)

	rec := doJSON(t, h, http.MethodGet, "/healthz", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /healthz: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if got := rec.Header().Get("Cache-Control"); got != "no-store" {
		t.Fatalf("GET /healthz Cache-Control: want %q, got %q", "no-store", got)
	}
	if got := rec.Header().Get("X-Content-Type-Options"); got != "nosniff" {
		t.Fatalf("GET /healthz X-Content-Type-Options: want %q, got %q", "nosniff", got)
	}
	if got := rec.Header().Get("Content-Type"); got != "application/json; charset=utf-8" {
		t.Fatalf("GET /healthz Content-Type: want %q, got %q", "application/json; charset=utf-8", got)
	}
	var health healthResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &health); err != nil {
		t.Fatalf("decode health: %v", err)
	}
	if health.Status != "ok" {
		t.Fatalf("expected status ok, got %q", health.Status)
	}

	rec = doJSON(t, h, http.MethodGet, "/api/v1/server", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/server: want 200, got %d", rec.Code)
	}
	var info serverInfoResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &info); err != nil {
		t.Fatalf("decode server info: %v", err)
	}
	if info.Name != "Mumbo Test" || info.RootChannelID != "root" || info.ChannelCount != 1 {
		t.Fatalf("unexpected server info: %+v", info)
	}
	if info.LiveKitURL != "ws://localhost:7880" || info.ProtocolVersion != "1" {
		t.Fatalf("unexpected server info metadata: %+v", info)
	}
	if info.MCPEndpoint != "/mcp" {
		t.Fatalf("expected mcp_endpoint /mcp, got %q", info.MCPEndpoint)
	}

	// Ensure no duplicate /api/v1/info route exists.
	infoRec := doJSON(t, h, http.MethodGet, "/api/v1/info", nil)
	if infoRec.Code != http.StatusNotFound {
		t.Fatalf("GET /api/v1/info: want 404, got %d", infoRec.Code)
	}
}

func TestHealthNoStoreAndUnthrottled(t *testing.T) {
	cfg := config.Config{
		ListenAddr:            ":0",
		LiveKitURL:            "ws://localhost:7880",
		LiveKitAPIKey:         testAPIKey,
		LiveKitAPISecret:      testAPISecret,
		ServerName:            "Mumbo Test",
		ServerVersion:         "0.1.0",
		ProtocolVersion:       "1",
		TokenTTL:              time.Hour,
		ShutdownTimeout:       5 * time.Second,
		StatusRateLimitPerMin: config.DefaultStatusRateLimitPerMin,
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	h := NewHandlerWithOptions(cfg, channel.NewStore(), minter, minter, nil)

	const totalRequests = config.DefaultStatusRateLimitPerMin + 30 // 150 > 120
	for i := range totalRequests {
		req := httptest.NewRequest(http.MethodGet, "/healthz", nil)
		req.RemoteAddr = "203.0.113.99:12345"
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)

		if rec.Code != http.StatusOK {
			t.Fatalf("request %d/%d: want 200 (never 429), got %d (%s)", i+1, totalRequests, rec.Code, rec.Body.String())
		}
		if got := rec.Header().Get("Cache-Control"); got != "no-store" {
			t.Fatalf("request %d/%d Cache-Control: want %q, got %q", i+1, totalRequests, "no-store", got)
		}
		if got := rec.Header().Get("X-Content-Type-Options"); got != "nosniff" {
			t.Fatalf("request %d/%d X-Content-Type-Options: want %q, got %q", i+1, totalRequests, "nosniff", got)
		}
		if got := rec.Header().Get("Content-Type"); got != "application/json; charset=utf-8" {
			t.Fatalf("request %d/%d Content-Type: want %q, got %q", i+1, totalRequests, "application/json; charset=utf-8", got)
		}
		if got := strings.TrimSpace(rec.Body.String()); got != `{"status":"ok"}` {
			t.Fatalf("request %d/%d body: want %q, got %q", i+1, totalRequests, `{"status":"ok"}`, got)
		}
	}
}

func TestServerInfoSanitizesLiveKitURLCredentials(t *testing.T) {
	cases := []struct {
		name string
		raw  string
		want string
	}{
		{
			name: "ws_userinfo_stripped",
			raw:  "ws://user:pass@localhost:7880",
			want: "ws://localhost:7880",
		},
		{
			name: "wss_userinfo_stripped_preserves_path",
			raw:  "wss://tok-user:s3cr3t@sfu.example.com:7443/rtc",
			want: "wss://sfu.example.com:7443/rtc",
		},
		{
			name: "clean_url_unchanged",
			raw:  "ws://localhost:7880",
			want: "ws://localhost:7880",
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			store := channel.NewStore()
			minter, err := livekit.NewMinter(testAPIKey, testAPISecret, time.Hour)
			if err != nil {
				t.Fatalf("NewMinter: %v", err)
			}
			cfg := config.Config{
				ListenAddr:       ":0",
				LiveKitURL:       tc.raw,
				LiveKitAPIKey:    testAPIKey,
				LiveKitAPISecret: testAPISecret,
				ServerName:       "Mumbo Test",
				ServerVersion:    "0.1.0",
				ProtocolVersion:  "1",
				TokenTTL:         time.Hour,
			}
			h := NewHandler(cfg, store, minter, minter, nil)
			rec := doJSON(t, h, http.MethodGet, "/api/v1/server", nil)
			if rec.Code != http.StatusOK {
				t.Fatalf("GET /api/v1/server: want 200, got %d (%s)", rec.Code, rec.Body.String())
			}
			var info serverInfoResponse
			if err := json.Unmarshal(rec.Body.Bytes(), &info); err != nil {
				t.Fatalf("decode server info: %v", err)
			}
			if info.LiveKitURL != tc.want {
				t.Fatalf("livekit_url: want %q, got %q", tc.want, info.LiveKitURL)
			}
			body := rec.Body.String()
			for _, forbidden := range []string{"user:pass", "pass@", "s3cr3t", "tok-user"} {
				if strings.Contains(body, forbidden) {
					t.Fatalf("server info leaked credential substring %q: %s", forbidden, body)
				}
			}
		})
	}
}

func TestServerInfoCapabilities(t *testing.T) {
	if config.DefaultAdminEnabled {
		t.Fatal("expected DefaultAdminEnabled to remain false")
	}
	if config.DefaultAdminListenAddr != "127.0.0.1:8090" {
		t.Fatalf("expected DefaultAdminListenAddr 127.0.0.1:8090, got %q", config.DefaultAdminListenAddr)
	}
	if config.DefaultAuthMode != string(mumboauth.AuthModeOptional) {
		t.Fatalf("expected DefaultAuthMode %q, got %q", mumboauth.AuthModeOptional, config.DefaultAuthMode)
	}
	if !config.DefaultAuthAllowLocalAccounts {
		t.Fatal("expected DefaultAuthAllowLocalAccounts to remain true")
	}

	const (
		bootstrapSecret = "cap-test-bootstrap-secret-924"
		rawPassphrase   = "cap-test-instance-passphrase-924"
	)
	passphraseHash, err := mumboauth.HashPassword(rawPassphrase)
	if err != nil {
		t.Fatalf("HashPassword: %v", err)
	}

	baseCfg := func() config.Config {
		return config.Config{
			ListenAddr:             ":0",
			LiveKitURL:             "ws://localhost:7880",
			LiveKitAPIKey:          testAPIKey,
			LiveKitAPISecret:       testAPISecret,
			ServerName:             "Mumbo Cap Test",
			ServerVersion:          "0.1.0",
			ProtocolVersion:        "1",
			TokenTTL:               time.Hour,
			AuthAllowLocalAccounts: config.DefaultAuthAllowLocalAccounts,
			AdminEnabled:           config.DefaultAdminEnabled,
			AdminListenAddr:        config.DefaultAdminListenAddr,
			InstancePassphraseHash: passphraseHash,
		}
	}

	cases := []struct {
		name               string
		mutate             func(*config.Config)
		opts               []Option
		wantAuthMode       string
		wantLocalAccounts  bool
		wantGuestDMs       bool
		wantAdminAvailable bool
		wantAdminCfgStatus int
	}{
		{
			name:               "default_all_off",
			wantAuthMode:       string(mumboauth.AuthModeOptional),
			wantLocalAccounts:  true,
			wantGuestDMs:       false,
			wantAdminAvailable: false,
			wantAdminCfgStatus: http.StatusNotFound,
		},
		{
			name: "admin_enabled_missing_token_fail_closed",
			mutate: func(c *config.Config) {
				c.AdminEnabled = true
				c.AdminBootstrapToken = ""
			},
			wantAuthMode:       string(mumboauth.AuthModeOptional),
			wantLocalAccounts:  true,
			wantGuestDMs:       false,
			wantAdminAvailable: false,
			wantAdminCfgStatus: http.StatusNotFound,
		},
		{
			name: "shared_admin_mounted",
			mutate: func(c *config.Config) {
				c.AdminEnabled = true
				c.AdminBootstrapToken = bootstrapSecret
				c.AdminMountPath = "/admin"
			},
			wantAuthMode:       string(mumboauth.AuthModeOptional),
			wantLocalAccounts:  true,
			wantGuestDMs:       false,
			wantAdminAvailable: true,
			wantAdminCfgStatus: http.StatusUnauthorized,
		},
		{
			name: "dedicated_admin_listener_isolated",
			mutate: func(c *config.Config) {
				c.AdminEnabled = true
				c.AdminBootstrapToken = bootstrapSecret
				c.AdminListenAddr = "127.0.0.1:8090"
				c.AdminMountPath = "/admin"
			},
			opts:               []Option{WithSharedAdminRoutes(false)},
			wantAuthMode:       string(mumboauth.AuthModeOptional),
			wantLocalAccounts:  true,
			wantGuestDMs:       false,
			wantAdminAvailable: false,
			wantAdminCfgStatus: http.StatusNotFound,
		},
		{
			name: "guest_direct_messages_enabled",
			mutate: func(c *config.Config) {
				c.GuestDirectMessages = true
			},
			wantAuthMode:       string(mumboauth.AuthModeOptional),
			wantLocalAccounts:  true,
			wantGuestDMs:       true,
			wantAdminAvailable: false,
			wantAdminCfgStatus: http.StatusNotFound,
		},
		{
			name: "local_accounts_disabled_explicit_false",
			mutate: func(c *config.Config) {
				c.AuthAllowLocalAccounts = false
			},
			wantAuthMode:       string(mumboauth.AuthModeOptional),
			wantLocalAccounts:  false,
			wantGuestDMs:       false,
			wantAdminAvailable: false,
			wantAdminCfgStatus: http.StatusNotFound,
		},
		{
			name: "auth_mode_optional",
			mutate: func(c *config.Config) {
				c.AuthMode = string(mumboauth.AuthModeOptional)
			},
			wantAuthMode:       string(mumboauth.AuthModeOptional),
			wantLocalAccounts:  true,
			wantGuestDMs:       false,
			wantAdminAvailable: false,
			wantAdminCfgStatus: http.StatusNotFound,
		},
		{
			name: "auth_mode_required",
			mutate: func(c *config.Config) {
				c.AuthMode = string(mumboauth.AuthModeRequired)
			},
			wantAuthMode:       string(mumboauth.AuthModeRequired),
			wantLocalAccounts:  true,
			wantGuestDMs:       false,
			wantAdminAvailable: false,
			wantAdminCfgStatus: http.StatusNotFound,
		},
		{
			name: "auth_mode_passphrase",
			mutate: func(c *config.Config) {
				c.AuthMode = string(mumboauth.AuthModePassphrase)
				c.InstancePassphraseHash = passphraseHash
			},
			wantAuthMode:       string(mumboauth.AuthModePassphrase),
			wantLocalAccounts:  true,
			wantGuestDMs:       false,
			wantAdminAvailable: false,
			wantAdminCfgStatus: http.StatusNotFound,
		},
		{
			name: "auth_mode_invite_only",
			mutate: func(c *config.Config) {
				c.AuthMode = string(mumboauth.AuthModeInviteOnly)
			},
			wantAuthMode:       string(mumboauth.AuthModeInviteOnly),
			wantLocalAccounts:  true,
			wantGuestDMs:       false,
			wantAdminAvailable: false,
			wantAdminCfgStatus: http.StatusNotFound,
		},
	}

	assertNoLeakage := func(t *testing.T, body string, cfg config.Config) {
		t.Helper()
		for _, forbidden := range []string{
			cfg.AdminListenAddr,
			"8090",
			"admin_listen_addr",
			"admin_mount_path",
			"bootstrap",
			bootstrapSecret,
			passphraseHash,
			rawPassphrase,
		} {
			if forbidden != "" && strings.Contains(body, forbidden) {
				t.Fatalf("GET /api/v1/server leaked forbidden substring %q: %s", forbidden, body)
			}
		}
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			cfg := baseCfg()
			if tc.mutate != nil {
				tc.mutate(&cfg)
			}
			minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
			if err != nil {
				t.Fatalf("NewMinter: %v", err)
			}
			h := NewHandlerWithOptions(cfg, channel.NewStore(), minter, minter, nil, tc.opts...)

			rec := doJSON(t, h, http.MethodGet, "/api/v1/server", nil)
			if rec.Code != http.StatusOK {
				t.Fatalf("GET /api/v1/server: want 200, got %d (%s)", rec.Code, rec.Body.String())
			}

			body := rec.Body.String()
			assertNoLeakage(t, body, cfg)

			var raw map[string]any
			if err := json.Unmarshal(rec.Body.Bytes(), &raw); err != nil {
				t.Fatalf("decode raw server info JSON: %v", err)
			}
			for _, boolKey := range []string{"allow_local_accounts", "guest_direct_messages", "admin_api_available"} {
				v, ok := raw[boolKey]
				if !ok {
					t.Fatalf("raw JSON omitted required capability boolean %q: %s", boolKey, body)
				}
				if _, isBool := v.(bool); !isBool {
					t.Fatalf("raw JSON key %q must be bool, got %T (%v)", boolKey, v, v)
				}
			}

			var info serverInfoResponse
			if err := json.Unmarshal(rec.Body.Bytes(), &info); err != nil {
				t.Fatalf("decode serverInfoResponse: %v", err)
			}
			if info.AuthMode != tc.wantAuthMode {
				t.Fatalf("auth_mode: want %q, got %q", tc.wantAuthMode, info.AuthMode)
			}
			if info.AllowLocalAccounts != tc.wantLocalAccounts {
				t.Fatalf("allow_local_accounts: want %v, got %v", tc.wantLocalAccounts, info.AllowLocalAccounts)
			}
			if info.GuestDirectMessages != tc.wantGuestDMs {
				t.Fatalf("guest_direct_messages: want %v, got %v", tc.wantGuestDMs, info.GuestDirectMessages)
			}
			if info.AdminAPIAvailable != tc.wantAdminAvailable {
				t.Fatalf("admin_api_available: want %v, got %v", tc.wantAdminAvailable, info.AdminAPIAvailable)
			}
			if !tc.wantLocalAccounts && !strings.Contains(body, `"allow_local_accounts":false`) {
				t.Fatalf("expected explicit \"allow_local_accounts\":false in raw JSON, got %s", body)
			}

			adminRec := doJSON(t, h, http.MethodGet, "/api/v1/admin/config", nil)
			if adminRec.Code != tc.wantAdminCfgStatus {
				t.Fatalf("GET /api/v1/admin/config: want %d, got %d (%s)", tc.wantAdminCfgStatus, adminRec.Code, adminRec.Body.String())
			}
		})
	}

	t.Run("uninitialized_admin_service_reports_false", func(t *testing.T) {
		cfg := baseCfg()
		cfg.AdminEnabled = true
		cfg.AdminBootstrapToken = bootstrapSecret
		srv := &Server{
			cfg:               cfg,
			channels:          channel.NewStore(),
			sharedAdminRoutes: true,
		}
		req := httptest.NewRequest(http.MethodGet, "/api/v1/server", nil)
		rec := httptest.NewRecorder()
		srv.handleServerInfo(rec, req)
		if rec.Code != http.StatusOK {
			t.Fatalf("handleServerInfo: want 200, got %d (%s)", rec.Code, rec.Body.String())
		}
		assertNoLeakage(t, rec.Body.String(), cfg)
		var info serverInfoResponse
		if err := json.Unmarshal(rec.Body.Bytes(), &info); err != nil {
			t.Fatalf("decode serverInfoResponse: %v", err)
		}
		if info.AdminAPIAvailable {
			t.Fatal("expected admin_api_available=false when s.admin is nil")
		}
	})
}

func TestChannelLifecycle(t *testing.T) {
	h := newTestHandler(t)

	// Root exists initially.
	rec := doJSON(t, h, http.MethodGet, "/api/v1/channels", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/channels: want 200, got %d", rec.Code)
	}
	var list channelListResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &list); err != nil {
		t.Fatalf("decode channels: %v", err)
	}
	if len(list.Channels) != 1 || list.Channels[0].ID != "root" {
		t.Fatalf("unexpected initial channels: %+v", list.Channels)
	}

	// Create parent channel.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id":   "root",
		"name":        "General",
		"description": "Main chat",
		"position":    1,
		"max_users":   16,
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("POST /api/v1/channels: want 201, got %d (%s)", rec.Code, rec.Body.String())
	}
	var general channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &general); err != nil {
		t.Fatalf("decode created channel: %v", err)
	}
	if general.Name != "General" || general.MaxUsers != 16 || general.RoomName() == "" {
		t.Fatalf("unexpected created channel: %+v", general)
	}

	// Duplicate sibling rejected with 409.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id": "root",
		"name":      "general",
	})
	if rec.Code != http.StatusConflict {
		t.Fatalf("duplicate channel: want 409, got %d", rec.Code)
	}

	// Missing parent rejected with 404.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id": "does-not-exist",
		"name":      "Orphan",
	})
	if rec.Code != http.StatusNotFound {
		t.Fatalf("missing parent: want 404, got %d", rec.Code)
	}

	// Unknown JSON field rejected with 400.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"name":    "Bad",
		"unknown": true,
	})
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("unknown field: want 400, got %d", rec.Code)
	}

	// Create child under general.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"parent_id": general.ID,
		"name":      "Voice Lab",
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("create child: want 201, got %d (%s)", rec.Code, rec.Body.String())
	}
	var child channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &child); err != nil {
		t.Fatalf("decode child: %v", err)
	}

	// Delete root rejected with 400.
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/root", nil)
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("delete root: want 400, got %d", rec.Code)
	}

	// Delete general with child rejected with 409.
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/"+general.ID, nil)
	if rec.Code != http.StatusConflict {
		t.Fatalf("delete parent with child: want 409, got %d", rec.Code)
	}

	// Delete child then parent succeeds.
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/"+child.ID, nil)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("delete child: want 204, got %d", rec.Code)
	}
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/"+general.ID, nil)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("delete general: want 204, got %d", rec.Code)
	}
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/"+general.ID, nil)
	if rec.Code != http.StatusNotFound {
		t.Fatalf("delete missing: want 404, got %d", rec.Code)
	}
}

func TestCreateToken(t *testing.T) {
	h := newTestHandler(t)

	rec := doJSON(t, h, http.MethodPost, "/api/v1/channels/missing/token", map[string]any{
		"identity": "alice",
	})
	if rec.Code != http.StatusNotFound {
		t.Fatalf("missing channel token: want 404, got %d", rec.Code)
	}

	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity": "   ",
	})
	if rec.Code != http.StatusBadRequest {
		t.Fatalf("blank identity: want 400, got %d", rec.Code)
	}

	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity":     "alice",
		"display_name": "Alice",
		"metadata":     "desktop",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /token: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	var resp joinTokenResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode token response: %v", err)
	}
	if resp.ChannelID != "root" || resp.RoomName != "mumbo-root" || resp.URL != "ws://localhost:7880" {
		t.Fatalf("unexpected token response: %+v", resp)
	}

	verifier, err := auth.ParseAPIToken(resp.Token)
	if err != nil {
		t.Fatalf("ParseAPIToken: %v", err)
	}
	_, claims, err := verifier.Verify(testAPISecret)
	if err != nil {
		t.Fatalf("Verify: %v", err)
	}
	if claims.Identity != "alice" || claims.Name != "Alice" || claims.Video == nil || claims.Video.Room != "mumbo-root" || !claims.Video.RoomJoin {
		t.Fatalf("unexpected claims: %+v", claims)
	}
	if !slices.Equal(claims.Video.CanPublishSources, []string{"microphone"}) {
		t.Fatalf("expected audio-only canPublishSources [microphone] on root, got %v", claims.Video.CanPublishSources)
	}
	assertTokenServerTimingHeader(
		t,
		rec.Header().Get("Server-Timing"),
		false,
		resp.Token, "alice", "Alice", "mumbo-root", "root", "desktop", testAPISecret, testAPIKey,
	)
}

func TestCreateTokenChannelMediaACL(t *testing.T) {
	h := newTestHandler(t)

	cases := []struct {
		name             string
		allowScreenShare bool
		allowVideo       bool
		wantSources      []string
	}{
		{"audio only", false, false, []string{"microphone"}},
		{"screen share only", true, false, []string{"microphone", "screen_share", "screen_share_audio"}},
		{"video only", false, true, []string{"microphone", "camera"}},
		{"both enabled", true, true, []string{"microphone", "screen_share", "screen_share_audio", "camera"}},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			createRec := doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
				"parent_id":          "root",
				"name":               "ACL " + tc.name,
				"allow_screen_share": tc.allowScreenShare,
				"allow_video":        tc.allowVideo,
			})
			if createRec.Code != http.StatusCreated {
				t.Fatalf("create channel: want 201, got %d (%s)", createRec.Code, createRec.Body.String())
			}
			var ch channel.Channel
			if err := json.Unmarshal(createRec.Body.Bytes(), &ch); err != nil {
				t.Fatalf("decode channel: %v", err)
			}
			if ch.AllowScreenShare != tc.allowScreenShare || ch.AllowVideo != tc.allowVideo {
				t.Fatalf("channel flags mismatch: want (%v,%v), got (%v,%v)", tc.allowScreenShare, tc.allowVideo, ch.AllowScreenShare, ch.AllowVideo)
			}

			tokRec := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token", map[string]any{
				"identity": "alice",
			})
			if tokRec.Code != http.StatusOK {
				t.Fatalf("create token: want 200, got %d (%s)", tokRec.Code, tokRec.Body.String())
			}
			var tok joinTokenResponse
			if err := json.Unmarshal(tokRec.Body.Bytes(), &tok); err != nil {
				t.Fatalf("decode token: %v", err)
			}
			verifier, err := auth.ParseAPIToken(tok.Token)
			if err != nil {
				t.Fatalf("ParseAPIToken: %v", err)
			}
			_, claims, err := verifier.Verify(testAPISecret)
			if err != nil {
				t.Fatalf("Verify: %v", err)
			}
			if !slices.Equal(claims.Video.CanPublishSources, tc.wantSources) {
				t.Fatalf("canPublishSources: want %v, got %v", tc.wantSources, claims.Video.CanPublishSources)
			}
		})
	}
}

func TestLiveKitWebhook(t *testing.T) {
	h := newTestHandler(t)
	body := []byte(`{"event":"room_started","room":{"name":"mumbo-root"}}`)

	// Missing auth header -> 401.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader(body))
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("missing auth: want 401, got %d", rec.Code)
	}

	// Signed webhook -> 200.
	sum := sha256.Sum256(body)
	digest := base64.StdEncoding.EncodeToString(sum[:])
	token, err := auth.NewAccessToken(testAPIKey, testAPISecret).
		SetValidFor(5 * time.Minute).
		SetSha256(digest).
		ToJWT()
	if err != nil {
		t.Fatalf("sign webhook token: %v", err)
	}

	req = httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader(body))
	req.Header.Set("Authorization", token)
	req.Header.Set("Content-Type", "application/webhook+json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("signed webhook: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Tampered body -> 401.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader([]byte(`{"event":"bad"}`)))
	req.Header.Set("Authorization", token)
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("tampered webhook: want 401, got %d", rec.Code)
	}
}

func TestPresenceWebhookRoundtripAndEmptyArray(t *testing.T) {
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    testAPIKey,
		LiveKitAPISecret: testAPISecret,
		ServerName:       "Mumbo Test",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
		ShutdownTimeout:  5 * time.Second,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	tracker := presence.NewTracker()
	rooms := &fakeRoomManager{}
	h := NewHandlerWithOptions(cfg, store, minter, minter, nil,
		WithRoomManager(rooms),
		WithPresenceTracker(tracker),
	)

	// Empty presence must serialize as [] (never null).
	rec := doJSON(t, h, http.MethodGet, "/api/v1/presence", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/presence empty: want 200, got %d", rec.Code)
	}
	if strings.TrimSpace(rec.Body.String()) != `{"participants":[]}` {
		t.Fatalf("expected exact empty array JSON, got %q", rec.Body.String())
	}

	// Join webhook.
	joinBody := []byte(`{"event":"participant_joined","room":{"name":"mumbo-root"},"participant":{"identity":"alice","name":"Alice","joined_at":"2026-12-24T12:00:00Z"}}`)
	if rec := postWebhook(t, h, joinBody); rec.Code != http.StatusOK {
		t.Fatalf("join webhook: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// Track published (muted audio).
	muteBody := []byte(`{"event":"track_published","room":{"name":"mumbo-root"},"participant":{"identity":"alice"},"track":{"type":"AUDIO","muted":true}}`)
	if rec := postWebhook(t, h, muteBody); rec.Code != http.StatusOK {
		t.Fatalf("track_published webhook: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	rec = doJSON(t, h, http.MethodGet, "/api/v1/presence", nil)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /api/v1/presence populated: want 200, got %d", rec.Code)
	}
	var resp presenceResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &resp); err != nil {
		t.Fatalf("decode presence: %v", err)
	}
	if len(resp.Participants) != 1 {
		t.Fatalf("expected 1 participant, got %d", len(resp.Participants))
	}
	p := resp.Participants[0]
	if p.Identity != "alice" || p.DisplayName != "Alice" || p.ChannelID != "root" || p.RoomName != "mumbo-root" || !p.IsMuted {
		t.Fatalf("unexpected participant: %+v", p)
	}
	if p.JoinedAt.UTC().Format(time.RFC3339) != "2026-12-24T12:00:00Z" {
		t.Fatalf("unexpected joined_at: %v", p.JoinedAt)
	}

	// Leave webhook returns empty [].
	leaveBody := []byte(`{"event":"participant_left","room":{"name":"mumbo-root"},"participant":{"identity":"alice"}}`)
	if rec := postWebhook(t, h, leaveBody); rec.Code != http.StatusOK {
		t.Fatalf("leave webhook: want 200, got %d", rec.Code)
	}
	rec = doJSON(t, h, http.MethodGet, "/api/v1/presence", nil)
	if strings.TrimSpace(rec.Body.String()) != `{"participants":[]}` {
		t.Fatalf("expected empty array after leave, got %q", rec.Body.String())
	}
}

func TestChannelCRUDRoomManagerAndMaxUsers(t *testing.T) {
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    testAPIKey,
		LiveKitAPISecret: testAPISecret,
		ServerName:       "Mumbo Test",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
		ShutdownTimeout:  5 * time.Second,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	tracker := presence.NewTracker()
	rooms := &fakeRoomManager{}
	ownerOpts, ownerAuth := newChannelOwnerOptions(t)
	h := withChannelOwner(NewHandlerWithOptions(cfg, store, minter, minter, nil, append(ownerOpts,
		WithRoomManager(rooms),
		WithPresenceTracker(tracker),
	)...), ownerAuth)

	// Create channel with max_users=1 triggers EnsureRoom.
	rec := doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"name":      "Duo",
		"max_users": 1,
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("create channel: want 201, got %d (%s)", rec.Code, rec.Body.String())
	}
	var ch channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &ch); err != nil {
		t.Fatalf("decode channel: %v", err)
	}
	if len(rooms.ensured) != 1 || rooms.ensured[0] != ch.RoomName() {
		t.Fatalf("expected EnsureRoom(%q), got %v", ch.RoomName(), rooms.ensured)
	}

	// Best-effort: even if EnsureRoom fails, channel creation still succeeds.
	rooms.ensureErr = errors.New("livekit down")
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"name": "OfflineRoom",
	})
	if rec.Code != http.StatusCreated {
		t.Fatalf("create channel when livekit down: want 201, got %d", rec.Code)
	}

	// Mark alice joined in Duo.
	joinBody := []byte(`{"event":"participant_joined","room":{"name":"` + ch.RoomName() + `"},"participant":{"identity":"alice","name":"Alice"}}`)
	if rec := postWebhook(t, h, joinBody); rec.Code != http.StatusOK {
		t.Fatalf("join Duo: want 200, got %d", rec.Code)
	}

	// Existing participant alice may still request a token (reconnect/refresh).
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token", map[string]any{
		"identity": "alice",
	})
	if rec.Code != http.StatusOK {
		t.Fatalf("existing participant token: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	// New participant bob rejected with 409 channel_full.
	rec = doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token", map[string]any{
		"identity": "bob",
	})
	if rec.Code != http.StatusConflict {
		t.Fatalf("full channel token: want 409, got %d (%s)", rec.Code, rec.Body.String())
	}
	var errResp errorEnvelope
	if err := json.Unmarshal(rec.Body.Bytes(), &errResp); err != nil {
		t.Fatalf("decode error envelope: %v", err)
	}
	if errResp.Error.Code != "channel_full" {
		t.Fatalf("expected error code channel_full, got %q", errResp.Error.Code)
	}

	// Deleting Duo clears presence and calls DeleteRoom (even if DeleteRoom fails).
	rooms.deleteErr = errors.New("livekit down")
	rec = doJSON(t, h, http.MethodDelete, "/api/v1/channels/"+ch.ID, nil)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("delete Duo: want 204, got %d", rec.Code)
	}
	if len(rooms.deleted) != 1 || rooms.deleted[0] != ch.RoomName() {
		t.Fatalf("expected DeleteRoom(%q), got %v", ch.RoomName(), rooms.deleted)
	}
	if tracker.RoomParticipantCount(ch.RoomName()) != 0 {
		t.Fatalf("expected presence cleared on channel delete")
	}
}

func TestMCPEndpointAndWebhookPresenceIntegration(t *testing.T) {
	h := newTestHandler(t)

	// Initialize over HTTP /mcp.
	initBody := []byte(`{"jsonrpc":"2.0","id":1,"method":"initialize","params":{"protocolVersion":"2025-03-26","capabilities":{},"clientInfo":{"name":"router-test","version":"1.0"}}}`)
	req := httptest.NewRequest(http.MethodPost, "/mcp", bytes.NewReader(initBody))
	asDirectLocalRequest(req)
	req.Header.Set("Content-Type", "application/json")
	rec := httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /mcp initialize: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Mcp-Session-Id") == "" {
		t.Fatalf("expected Mcp-Session-Id response header")
	}

	// Send signed participant_joined webhook and inspect it via MCP list_presence.
	whBody := []byte(`{"event":"participant_joined","room":{"name":"mumbo-root"},"participant":{"identity":"alice","name":"Alice"}}`)
	sum := sha256.Sum256(whBody)
	digest := base64.StdEncoding.EncodeToString(sum[:])
	token, err := auth.NewAccessToken(testAPIKey, testAPISecret).
		SetValidFor(5 * time.Minute).
		SetSha256(digest).
		ToJWT()
	if err != nil {
		t.Fatalf("sign webhook token: %v", err)
	}
	req = httptest.NewRequest(http.MethodPost, "/api/v1/webhooks/livekit", bytes.NewReader(whBody))
	req.Header.Set("Authorization", token)
	req.Header.Set("Content-Type", "application/webhook+json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST webhook: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}

	callBody := []byte(`{"jsonrpc":"2.0","id":2,"method":"tools/call","params":{"name":"list_presence","arguments":{}}}`)
	req = httptest.NewRequest(http.MethodPost, "/mcp", bytes.NewReader(callBody))
	asDirectLocalRequest(req)
	req.Header.Set("Content-Type", "application/json")
	rec = httptest.NewRecorder()
	h.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("POST /mcp list_presence: want 200, got %d (%s)", rec.Code, rec.Body.String())
	}
	if !bytes.Contains(rec.Body.Bytes(), []byte("alice")) || !bytes.Contains(rec.Body.Bytes(), []byte("mumbo-root")) {
		t.Fatalf("expected alice in mumbo-root via MCP list_presence, got %s", rec.Body.String())
	}
}

func TestAdminRoutesDisabledByDefaultFailClosed(t *testing.T) {
	h := newTestHandler(t)
	for _, tc := range []struct {
		method string
		path   string
	}{
		{http.MethodPost, "/api/v1/admin/auth/login"},
		{http.MethodPost, "/api/v1/admin/auth/logout"},
		{http.MethodGet, "/api/v1/admin/auth/me"},
		{http.MethodGet, "/api/v1/admin/config"},
	} {
		rec := doJSON(t, h, tc.method, tc.path, nil)
		if rec.Code != http.StatusNotFound {
			t.Errorf("%s %s with default config: got %d, want 404", tc.method, tc.path, rec.Code)
		}
	}

	// AdminEnabled=true without bootstrap token must remain fail-closed (404).
	cfg := config.Config{
		ListenAddr:       ":0",
		LiveKitURL:       "ws://localhost:7880",
		LiveKitAPIKey:    testAPIKey,
		LiveKitAPISecret: testAPISecret,
		ServerName:       "Mumbo Test",
		ServerVersion:    "0.1.0",
		ProtocolVersion:  "1",
		TokenTTL:         time.Hour,
		ShutdownTimeout:  5 * time.Second,
		AdminEnabled:     true,
		AdminListenAddr:  config.DefaultAdminListenAddr,
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	hNoToken := NewHandler(cfg, store, minter, minter, nil)
	if rec := doJSON(t, hNoToken, http.MethodGet, "/api/v1/admin/config", nil); rec.Code != http.StatusNotFound {
		t.Fatalf("admin enabled without token: got %d, want 404", rec.Code)
	}
	if adminHandler := NewAdminHandler(cfg, nil, nil); adminHandler != nil {
		t.Fatal("expected NewAdminHandler to return nil without bootstrap token")
	}
}

func TestAdminAuthLifecycleConfigRedactionAndDedicatedHandler(t *testing.T) {
	const (
		bootstrapSecret = "admin-bootstrap-super-secret-value"
		mcpSecret       = "mcp-auth-super-secret-value"
		s3AccessKeyID   = "AKIA-TEST-FULL-KEY-ID-12345"
		s3SecretKey     = "s3-super-secret-access-key-value"
	)
	cfg := config.Config{
		ListenAddr:                  ":0",
		LiveKitURL:                  "ws://user:pass@localhost:7880",
		LiveKitAPIKey:               testAPIKey,
		LiveKitAPISecret:            testAPISecret,
		ServerName:                  "Mumbo Admin Test",
		ServerVersion:               "0.1.0",
		ProtocolVersion:             "1",
		DBDriver:                    config.DBDriverPostgres,
		DBDSN:                       "postgres://mumbo:db-secret-pass@127.0.0.1:5432/mumbo?sslmode=disable",
		AttachmentS3Bucket:          "mumbo-attachments-test",
		AttachmentS3Endpoint:        "https://s3user:s3pass@s3.example.com",
		AttachmentS3Region:          "us-west-2",
		AttachmentS3Prefix:          "prod/attachments",
		AttachmentS3AccessKeyID:     s3AccessKeyID,
		AttachmentS3SecretAccessKey: s3SecretKey,
		AttachmentS3PathStyle:       true,
		TokenTTL:                    time.Hour,
		ShutdownTimeout:             5 * time.Second,
		MCPEnabled:                  true,
		MCPPath:                     "/mcp",
		MCPAuthToken:                mcpSecret,
		AdminEnabled:                true,
		AdminListenAddr:             config.DefaultAdminListenAddr,
		AdminMountPath:              "/admin",
		AdminBootstrapToken:         bootstrapSecret,
		AdminCookieSecure:           true,
		MetricsAddr:                 "127.0.0.1:9090",
		RedisAddr:                   "127.0.0.1:6379",
		ServerLoopbackEnabled:       true,
		PublicStatsEnabled:          true,
		TrustedProxies:              []netip.Prefix{netip.MustParsePrefix("10.0.0.0/8")},
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	sharedHandler := NewHandler(cfg, store, minter, minter, nil)

	// Unauthenticated /me and /config -> 401.
	for _, path := range []string{"/api/v1/admin/auth/me", "/api/v1/admin/config"} {
		rec := doJSON(t, sharedHandler, http.MethodGet, path, nil)
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("unauthenticated GET %s: got %d, want 401", path, rec.Code)
		}
	}

	// Disallowed Origin on login -> 403.
	req := httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/login", strings.NewReader(`{"token":"`+bootstrapSecret+`"}`))
	req.Header.Set("Content-Type", "application/json")
	req.Header.Set("Origin", "https://evil.example.com")
	rec := httptest.NewRecorder()
	sharedHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("disallowed Origin login: got %d, want 403", rec.Code)
	}

	// Wrong token on login -> 401.
	rec = doJSON(t, sharedHandler, http.MethodPost, "/api/v1/admin/auth/login", map[string]string{"token": "wrong"})
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("wrong token login: got %d, want 401", rec.Code)
	}

	// Valid login issues HttpOnly, SameSite=Strict, Secure, Path=/api/v1/admin cookie.
	rec = doJSON(t, sharedHandler, http.MethodPost, "/api/v1/admin/auth/login", map[string]string{"token": bootstrapSecret})
	if rec.Code != http.StatusOK {
		t.Fatalf("valid login: got %d (%s)", rec.Code, rec.Body.String())
	}
	if rec.Header().Get("Cache-Control") != "no-store" {
		t.Fatalf("expected Cache-Control: no-store, got %q", rec.Header().Get("Cache-Control"))
	}
	cookies := rec.Result().Cookies()
	if len(cookies) != 1 {
		t.Fatalf("expected 1 cookie, got %d", len(cookies))
	}
	c := cookies[0]
	if c.Name != adminauth.SessionCookieName || !c.HttpOnly || !c.Secure || c.SameSite != http.SameSiteStrictMode || c.Path != adminauth.SharedCookiePath {
		t.Fatalf("unexpected cookie attributes: %+v", c)
	}
	var loginResp adminSessionResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &loginResp); err != nil {
		t.Fatalf("decode login response: %v", err)
	}
	if loginResp.Role != "admin" || loginResp.AuthMethod != "session" || loginResp.CSRFToken == "" {
		t.Fatalf("unexpected login response: %+v", loginResp)
	}
	if strings.Contains(rec.Body.String(), bootstrapSecret) || strings.Contains(rec.Body.String(), c.Value) {
		t.Fatal("login response leaked bootstrap token or raw session id")
	}

	// GET /me with session cookie succeeds.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/admin/auth/me", nil)
	req.AddCookie(c)
	rec = httptest.NewRecorder()
	sharedHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /me with cookie: got %d (%s)", rec.Code, rec.Body.String())
	}

	// GET /config with session cookie redacts all secrets and strips URL credentials.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/admin/config", nil)
	req.AddCookie(c)
	rec = httptest.NewRecorder()
	sharedHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /config with cookie: got %d (%s)", rec.Code, rec.Body.String())
	}
	bodyStr := rec.Body.String()
	for _, secret := range []string{testAPISecret, mcpSecret, bootstrapSecret, c.Value, "user:pass@", "db-secret-pass", "postgres://", s3AccessKeyID, s3SecretKey, "s3user:s3pass@"} {
		if strings.Contains(bodyStr, secret) {
			t.Fatalf("GET /config leaked secret %q in response: %s", secret, bodyStr)
		}
	}
	var cfgResp adminConfigResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &cfgResp); err != nil {
		t.Fatalf("decode config response: %v", err)
	}
	if cfgResp.AttachmentBackend.Value != "s3" {
		t.Fatalf("unexpected attachment_backend: %+v", cfgResp.AttachmentBackend)
	}
	if cfgResp.AttachmentS3Bucket.Value != "mumbo-attachments-test" || cfgResp.AttachmentS3Region.Value != "us-west-2" || cfgResp.AttachmentS3Prefix.Value != "prod/attachments" || !cfgResp.AttachmentS3PathStyle.Value {
		t.Fatalf("unexpected attachment s3 metadata: bucket=%+v region=%+v prefix=%+v pathStyle=%+v", cfgResp.AttachmentS3Bucket, cfgResp.AttachmentS3Region, cfgResp.AttachmentS3Prefix, cfgResp.AttachmentS3PathStyle)
	}
	if cfgResp.AttachmentS3Endpoint.Value != "https://s3.example.com" {
		t.Fatalf("expected sanitized attachment_s3_endpoint, got %q", cfgResp.AttachmentS3Endpoint.Value)
	}
	if !cfgResp.AttachmentS3AccessKeyID.Configured || !cfgResp.AttachmentS3AccessKeyID.Redacted || cfgResp.AttachmentS3AccessKeyID.Masked != "AKI***" {
		t.Fatalf("unexpected masked attachment_s3_access_key_id: %+v", cfgResp.AttachmentS3AccessKeyID)
	}
	if !cfgResp.AttachmentS3SecretAccessKey.Configured || !cfgResp.AttachmentS3SecretAccessKey.Redacted || cfgResp.AttachmentS3SecretAccessKey.Masked != "" {
		t.Fatalf("unexpected attachment_s3_secret_access_key: %+v", cfgResp.AttachmentS3SecretAccessKey)
	}
	if cfgResp.DBDriver.Value != config.DBDriverPostgres {
		t.Fatalf("unexpected db_driver: %+v", cfgResp.DBDriver)
	}
	if !cfgResp.DBDSN.Configured || !cfgResp.DBDSN.Redacted {
		t.Fatalf("unexpected db_dsn: %+v", cfgResp.DBDSN)
	}
	if cfgResp.AdminMountPath.Value != "/admin" || cfgResp.MetricsAddr.Value != "127.0.0.1:9090" || cfgResp.RedisAddr.Value != "127.0.0.1:6379" {
		t.Fatalf("unexpected ops fields: mount=%+v metrics=%+v redis=%+v", cfgResp.AdminMountPath, cfgResp.MetricsAddr, cfgResp.RedisAddr)
	}
	if !cfgResp.ServerLoopbackEnabled.Value || !cfgResp.PublicStatsEnabled.Value {
		t.Fatalf("unexpected toggle fields: loopback=%+v stats=%+v", cfgResp.ServerLoopbackEnabled, cfgResp.PublicStatsEnabled)
	}
	if !cfgResp.LiveKitAPIKey.Configured || !cfgResp.LiveKitAPIKey.Redacted || cfgResp.LiveKitAPIKey.Masked != "dev***" {
		t.Fatalf("unexpected masked livekit_api_key: %+v", cfgResp.LiveKitAPIKey)
	}
	if !cfgResp.LiveKitAPISecret.Configured || !cfgResp.LiveKitAPISecret.Redacted {
		t.Fatalf("unexpected livekit_api_secret: %+v", cfgResp.LiveKitAPISecret)
	}
	if !cfgResp.MCPAuthToken.Configured || !cfgResp.MCPAuthToken.Redacted {
		t.Fatalf("unexpected mcp_auth_token: %+v", cfgResp.MCPAuthToken)
	}
	if !cfgResp.AdminBootstrapToken.Configured || !cfgResp.AdminBootstrapToken.Redacted {
		t.Fatalf("unexpected admin_bootstrap_token: %+v", cfgResp.AdminBootstrapToken)
	}
	if cfgResp.LiveKitURL.Value != "ws://localhost:7880" {
		t.Fatalf("expected sanitized livekit_url, got %q", cfgResp.LiveKitURL.Value)
	}
	if len(cfgResp.TrustedProxies.Value) != 1 || cfgResp.TrustedProxies.Value[0] != "10.0.0.0/8" {
		t.Fatalf("unexpected trusted_proxies: %+v", cfgResp.TrustedProxies)
	}

	// Logout without CSRF token rejected with 403.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/logout", nil)
	req.AddCookie(c)
	rec = httptest.NewRecorder()
	sharedHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusForbidden {
		t.Fatalf("logout without CSRF: got %d, want 403", rec.Code)
	}

	// Logout with CSRF token succeeds (204) and invalidates session.
	req = httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/logout", nil)
	req.AddCookie(c)
	req.Header.Set(adminauth.CSRFHeaderName, loginResp.CSRFToken)
	rec = httptest.NewRecorder()
	sharedHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("logout with CSRF: got %d, want 204", rec.Code)
	}
	req = httptest.NewRequest(http.MethodGet, "/api/v1/admin/auth/me", nil)
	req.AddCookie(c)
	rec = httptest.NewRecorder()
	sharedHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusUnauthorized {
		t.Fatalf("GET /me after logout: got %d, want 401", rec.Code)
	}

	// Bearer token works on /me and /config and bypasses CSRF on /logout.
	req = httptest.NewRequest(http.MethodGet, "/api/v1/admin/auth/me", nil)
	req.Header.Set("Authorization", "Bearer "+bootstrapSecret)
	rec = httptest.NewRecorder()
	sharedHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusOK {
		t.Fatalf("GET /me with bearer: got %d, want 200", rec.Code)
	}
	var bearerMe adminSessionResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &bearerMe); err != nil {
		t.Fatalf("decode bearer me: %v", err)
	}
	if bearerMe.AuthMethod != "bearer" || bearerMe.CSRFToken != "" {
		t.Fatalf("unexpected bearer /me response: %+v", bearerMe)
	}
	req = httptest.NewRequest(http.MethodPost, "/api/v1/admin/auth/logout", nil)
	req.Header.Set("Authorization", "Bearer "+bootstrapSecret)
	rec = httptest.NewRecorder()
	sharedHandler.ServeHTTP(rec, req)
	if rec.Code != http.StatusNoContent {
		t.Fatalf("POST /logout with bearer: got %d, want 204", rec.Code)
	}

	// Dedicated admin listener handler sets cookie Path=/ and isolates public handler when disabled.
	dedicatedHandler := NewAdminHandler(cfg, nil, nil)
	if dedicatedHandler == nil {
		t.Fatal("expected non-nil dedicated admin handler")
	}
	rec = doJSON(t, dedicatedHandler, http.MethodPost, "/api/v1/admin/auth/login", map[string]string{"token": bootstrapSecret})
	if rec.Code != http.StatusOK {
		t.Fatalf("dedicated login: got %d", rec.Code)
	}
	if gotPath := rec.Result().Cookies()[0].Path; gotPath != adminauth.DefaultCookiePath {
		t.Fatalf("dedicated cookie path: got %q, want %q", gotPath, adminauth.DefaultCookiePath)
	}

	// Main handler with WithSharedAdminRoutes(false) keeps /api/v1/admin/* unmounted.
	publicOnly := NewHandlerWithOptions(cfg, store, minter, minter, nil, WithSharedAdminRoutes(false))
	if rec := doJSON(t, publicOnly, http.MethodGet, "/api/v1/admin/config", nil); rec.Code != http.StatusNotFound {
		t.Fatalf("public-only handler should return 404 for admin config, got %d", rec.Code)
	}
}

func TestAdminLoginRateLimitReturns429(t *testing.T) {
	cfg := config.Config{
		ListenAddr:          ":0",
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		ShutdownTimeout:     5 * time.Second,
		AdminEnabled:        true,
		AdminBootstrapToken: "bootstrap-secret",
	}
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	svc, err := adminauth.NewService(adminauth.Options{
		BootstrapToken: cfg.AdminBootstrapToken,
		Limiter:        adminauth.NewLoginRateLimiter(2, time.Minute, func() time.Time { return now }),
		CookiePath:     adminauth.SharedCookiePath,
		Clock:          func() time.Time { return now },
	})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}
	store := channel.NewStore()
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	h := NewHandlerWithOptions(cfg, store, minter, minter, nil, WithAdminService(svc))

	for i := 0; i < 2; i++ {
		rec := doJSON(t, h, http.MethodPost, "/api/v1/admin/auth/login", map[string]string{"token": "bad"})
		if rec.Code != http.StatusUnauthorized {
			t.Fatalf("attempt %d: got %d, want 401", i+1, rec.Code)
		}
	}
	rec := doJSON(t, h, http.MethodPost, "/api/v1/admin/auth/login", map[string]string{"token": "bad"})
	if rec.Code != http.StatusTooManyRequests {
		t.Fatalf("attempt 3: got %d, want 429", rec.Code)
	}
	if rec.Header().Get("Retry-After") == "" {
		t.Fatal("expected Retry-After header on 429 response")
	}
}

func TestE2EEChannelContractAndFailClosed(t *testing.T) {
	store := channel.NewStore()
	cfg := config.Config{
		LiveKitURL:          "ws://localhost:7880",
		LiveKitAPIKey:       testAPIKey,
		LiveKitAPISecret:    testAPISecret,
		ServerName:          "Mumbo Test",
		ServerVersion:       "0.1.0",
		ProtocolVersion:     "1",
		TokenTTL:            time.Hour,
		ShutdownTimeout:     5 * time.Second,
		AdminEnabled:        true,
		AdminBootstrapToken: "bootstrap-secret",
	}
	minter, err := livekit.NewMinter(cfg.LiveKitAPIKey, cfg.LiveKitAPISecret, cfg.TokenTTL)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	ownerOpts, ownerAuth := newChannelOwnerOptions(t)
	h := withChannelOwner(NewHandlerWithOptions(cfg, store, minter, minter, nil, ownerOpts...), ownerAuth)

	// Reject unknown plaintext key fields on channel creation.
	recBadKey := doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"name":         "Leak Attempt",
		"e2ee_enabled": true,
		"e2ee_key":     "super-secret-plaintext-key",
	})
	if recBadKey.Code != http.StatusBadRequest {
		t.Fatalf("plaintext key field: want 400, got %d (%s)", recBadKey.Code, recBadKey.Body.String())
	}

	// Create an E2EE-enabled channel (defaults e2ee_mode to sframe_shared_key).
	recCreate := doJSON(t, h, http.MethodPost, "/api/v1/channels", map[string]any{
		"name":         "Private Room",
		"e2ee_enabled": true,
	})
	if recCreate.Code != http.StatusCreated {
		t.Fatalf("create E2EE channel: want 201, got %d (%s)", recCreate.Code, recCreate.Body.String())
	}
	var ch channel.Channel
	if err := json.Unmarshal(recCreate.Body.Bytes(), &ch); err != nil {
		t.Fatalf("decode created channel: %v", err)
	}
	if !ch.E2EEEnabled || ch.E2EEMode != channel.E2EEModeSFrameSharedKey {
		t.Fatalf("unexpected E2EE policy on created channel: %+v", ch)
	}

	// GET /api/v1/channels/{id} returns E2EE metadata.
	recGet := doJSON(t, h, http.MethodGet, "/api/v1/channels/"+ch.ID, nil)
	if recGet.Code != http.StatusOK {
		t.Fatalf("get E2EE channel: want 200, got %d (%s)", recGet.Code, recGet.Body.String())
	}
	var fetched channel.Channel
	if err := json.Unmarshal(recGet.Body.Bytes(), &fetched); err != nil {
		t.Fatalf("decode fetched channel: %v", err)
	}
	if !fetched.E2EEEnabled || fetched.E2EEMode != channel.E2EEModeSFrameSharedKey {
		t.Fatalf("unexpected E2EE policy on fetched channel: %+v", fetched)
	}

	// GET missing channel returns 404.
	if recMissing := doJSON(t, h, http.MethodGet, "/api/v1/channels/nonexistent", nil); recMissing.Code != http.StatusNotFound {
		t.Fatalf("get missing channel: want 404, got %d", recMissing.Code)
	}

	// Join token exposes e2ee_enabled and e2ee_mode.
	recTok := doJSON(t, h, http.MethodPost, "/api/v1/channels/"+ch.ID+"/token", map[string]any{
		"identity":     "alice",
		"display_name": "Alice",
	})
	if recTok.Code != http.StatusOK {
		t.Fatalf("mint E2EE token: want 200, got %d (%s)", recTok.Code, recTok.Body.String())
	}
	var tokResp joinTokenResponse
	if err := json.Unmarshal(recTok.Body.Bytes(), &tokResp); err != nil {
		t.Fatalf("decode joinTokenResponse: %v", err)
	}
	if !tokResp.E2EEEnabled || tokResp.E2EEMode != channel.E2EEModeSFrameSharedKey {
		t.Fatalf("unexpected E2EE policy on token response: %+v", tokResp)
	}

	// Ensure default root channel reports false / none on token minting.
	rootTok := doJSON(t, h, http.MethodPost, "/api/v1/channels/root/token", map[string]any{
		"identity": "bob",
	})
	if rootTok.Code != http.StatusOK {
		t.Fatalf("mint root token: want 200, got %d (%s)", rootTok.Code, rootTok.Body.String())
	}
	var rootResp joinTokenResponse
	if err := json.Unmarshal(rootTok.Body.Bytes(), &rootResp); err != nil {
		t.Fatalf("decode root token response: %v", err)
	}
	if rootResp.E2EEEnabled || rootResp.E2EEMode != channel.E2EEModeNone {
		t.Fatalf("expected root token E2EE false/none, got %+v", rootResp)
	}

	// Admin privileged agent/recorder tokens must fail-closed on E2EE channels.
	loginRec := doJSON(t, h, http.MethodPost, "/api/v1/admin/auth/login", map[string]string{"token": "bootstrap-secret"})
	if loginRec.Code != http.StatusOK {
		t.Fatalf("admin login: want 200, got %d", loginRec.Code)
	}
	var loginPayload struct {
		CSRFToken string `json:"csrf_token"`
	}
	if err := json.Unmarshal(loginRec.Body.Bytes(), &loginPayload); err != nil {
		t.Fatalf("decode login: %v", err)
	}
	cookie := loginRec.Result().Cookies()[0]

	for _, tc := range []struct {
		name string
		body map[string]any
	}{
		{name: "agent", body: map[string]any{"identity": "ai-bot", "agent": true}},
		{name: "recorder", body: map[string]any{"identity": "egress-1", "recorder": true}},
	} {
		reqBody, _ := json.Marshal(tc.body)
		req := httptest.NewRequest(http.MethodPost, "/api/v1/admin/channels/"+ch.ID+"/token", bytes.NewReader(reqBody))
		req.Header.Set("Content-Type", "application/json")
		req.Header.Set("X-CSRF-Token", loginPayload.CSRFToken)
		req.AddCookie(cookie)
		rec := httptest.NewRecorder()
		h.ServeHTTP(rec, req)
		if rec.Code != http.StatusConflict {
			t.Fatalf("%s on E2EE channel: want 409, got %d (%s)", tc.name, rec.Code, rec.Body.String())
		}
		var errResp errorEnvelope
		if err := json.Unmarshal(rec.Body.Bytes(), &errResp); err != nil {
			t.Fatalf("decode error envelope: %v", err)
		}
		if errResp.Error.Code != "e2ee_incompatible_grant" {
			t.Fatalf("%s on E2EE channel: want error code e2ee_incompatible_grant, got %q", tc.name, errResp.Error.Code)
		}
	}
}
