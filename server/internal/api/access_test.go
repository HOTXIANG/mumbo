package api

import (
	"context"
	"encoding/json"
	"net/http"
	"net/http/httptest"
	"strings"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/rbac"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

// asDirectLocalRequest makes req look like it came straight from this machine,
// which MCP requires when no auth token is configured.
func asDirectLocalRequest(req *http.Request) *http.Request {
	req.RemoteAddr = "127.0.0.1:50000"
	req.Host = "127.0.0.1:8080"
	return req
}

// newChannelOwnerOptions returns options that register a signed-in owner
// account, plus the Authorization header value of its session.
func newChannelOwnerOptions(t *testing.T) ([]Option, string) {
	t.Helper()
	ctx := context.Background()
	svc, err := auth.NewService(auth.Options{Mode: auth.AuthModeOptional, AllowLocalAccounts: true})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}
	sess, err := svc.CreateSession(ctx, auth.SessionRequest{Mode: auth.SessionModeGuest, DisplayName: "Owner"})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	userStore := users.NewMemoryStore()
	if _, err := userStore.Create(ctx, users.CreateInput{Identity: sess.User.ID, DisplayName: "Owner", Roles: []string{"owner"}}); err != nil {
		t.Fatalf("create owner: %v", err)
	}
	return []Option{WithAuthService(svc), WithUserStore(userStore)}, "Bearer " + sess.AccessToken
}

// withChannelOwner signs channel management requests that carry no credentials
// with the owner session. All other requests pass through unchanged.
func withChannelOwner(h http.Handler, ownerAuth string) http.Handler {
	return http.HandlerFunc(func(w http.ResponseWriter, r *http.Request) {
		rest, isChannel := strings.CutPrefix(r.URL.Path, "/api/v1/channels")
		manages := isChannel && strings.Count(rest, "/") <= 1 &&
			(r.Method == http.MethodPost || r.Method == http.MethodPatch || r.Method == http.MethodDelete)
		if manages && r.Header.Get("Authorization") == "" {
			r.Header.Set("Authorization", ownerAuth)
		}
		h.ServeHTTP(w, r)
	})
}

type accessEnv struct {
	h      http.Handler
	store  *channel.Store
	minter *livekit.Minter
	svc    *auth.Service
	users  users.Store
	acl    acl.Store
	hub    *PublicEventHub
	open   channel.Channel
	secret channel.Channel
}

func newAccessEnv(t *testing.T, mode auth.AuthMode) *accessEnv {
	t.Helper()
	hash := ""
	if mode == auth.AuthModePassphrase {
		var err error
		if hash, err = auth.HashPassword("instance-pass-1"); err != nil {
			t.Fatalf("HashPassword: %v", err)
		}
	}
	svc, err := auth.NewService(auth.Options{Mode: mode, AllowLocalAccounts: true, InstancePassphraseHash: hash})
	if err != nil {
		t.Fatalf("NewService: %v", err)
	}
	cfg := config.Config{
		LiveKitURL: "ws://localhost:7880", LiveKitAPIKey: testAPIKey, LiveKitAPISecret: testAPISecret,
		TokenTTL: time.Hour, AuthMode: string(mode), ServerLoopbackEnabled: true,
		AdminEnabled: true, AdminBootstrapToken: "bootstrap-secret",
	}
	minter, err := livekit.NewMinter(testAPIKey, testAPISecret, time.Hour)
	if err != nil {
		t.Fatalf("NewMinter: %v", err)
	}
	e := &accessEnv{store: channel.NewStore(), minter: minter, svc: svc, users: users.NewMemoryStore(), acl: acl.NewMemoryStore(), hub: NewPublicEventHub(64)}
	if e.open, err = e.store.Create(channel.CreateRequest{Name: "Open"}); err != nil {
		t.Fatal(err)
	}
	if e.secret, err = e.store.Create(channel.CreateRequest{ParentID: e.open.ID, Name: "Secret", Password: "hunter2x"}); err != nil {
		t.Fatal(err)
	}
	e.h = NewHandlerWithOptions(cfg, e.store, minter, minter, nil,
		WithAuthService(svc), WithUserStore(e.users), WithACLStore(e.acl), WithPublicEventHub(e.hub))
	return e
}

// account registers a user in any auth mode and returns its ID and session header.
func (e *accessEnv) account(t *testing.T, roles ...string) (string, string) {
	t.Helper()
	ctx := context.Background()
	inv, err := e.svc.CreateInvite(ctx, auth.CreateInviteInput{MaxUses: 1})
	if err != nil {
		t.Fatalf("CreateInvite: %v", err)
	}
	sess, err := e.svc.CreateSession(ctx, auth.SessionRequest{Mode: auth.SessionModeInvite, InviteCode: inv.Code, DisplayName: "User"})
	if err != nil {
		t.Fatalf("CreateSession: %v", err)
	}
	if len(roles) > 0 {
		if _, err := e.users.Create(ctx, users.CreateInput{Identity: sess.User.ID, Roles: roles}); err != nil {
			t.Fatalf("create user: %v", err)
		}
	}
	return sess.User.ID, "Bearer " + sess.AccessToken
}

func (e *accessEnv) do(method, path, authHeader, body string) *httptest.ResponseRecorder {
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	if authHeader != "" {
		req.Header.Set("Authorization", authHeader)
	}
	rec := httptest.NewRecorder()
	e.h.ServeHTTP(rec, req)
	return rec
}

func (e *accessEnv) want(t *testing.T, label, method, path, authHeader, body string, code int) *httptest.ResponseRecorder {
	t.Helper()
	rec := e.do(method, path, authHeader, body)
	if rec.Code != code {
		t.Fatalf("%s: want %d, got %d (%s)", label, code, rec.Code, rec.Body.String())
	}
	return rec
}

func msgBody(n int, text string) string {
	return `{"client_msg_id":"` + uuidForTest(n) + `","body":"` + text + `"}`
}

var allAuthModes = []auth.AuthMode{auth.AuthModeOptional, auth.AuthModeRequired, auth.AuthModePassphrase, auth.AuthModeInviteOnly}

func TestChannelManagementRequiresPermission(t *testing.T) {
	for _, mode := range allAuthModes {
		t.Run(string(mode), func(t *testing.T) {
			e := newAccessEnv(t, mode)
			_, member := e.account(t, "member")
			ownerID, owner := e.account(t, "owner")
			joinToken := mintBearerForTest(t, e.minter, ownerID, e.open.RoomName())
			path := "/api/v1/channels/" + e.secret.ID

			for _, c := range []struct {
				who, header string
				code        int
			}{
				{"anonymous", "", 401},
				{"join token", joinToken, 401},
				{"member", member, 403},
			} {
				e.want(t, c.who+" create", "POST", "/api/v1/channels", c.header, `{"name":"X"}`, c.code)
				e.want(t, c.who+" update", "PATCH", path, c.header, `{"clear_password":true}`, c.code)
				e.want(t, c.who+" delete", "DELETE", path, c.header, "", c.code)
			}
			if got, err := e.store.Get(e.secret.ID); err != nil || !got.HasPassword {
				t.Fatalf("channel changed by a refused caller: %+v %v", got, err)
			}

			e.want(t, "owner create", "POST", "/api/v1/channels", owner, `{"name":"X"}`, 201)
			e.want(t, "owner missing parent", "POST", "/api/v1/channels", owner, `{"name":"Y","parent_id":"nope"}`, 404)
			e.want(t, "owner update", "PATCH", path, owner, `{"description":"d"}`, 200)
			e.want(t, "owner delete", "DELETE", path, owner, "", 204)
		})
	}
}

func TestChannelMoveRequiresPermissionOnNewParent(t *testing.T) {
	e := newAccessEnv(t, auth.AuthModeRequired)
	id, header := e.account(t, "member")
	if _, err := e.acl.Put(context.Background(), acl.PutInput{
		ChannelID: e.open.ID, InheritParentACL: true,
		Rules: []acl.Rule{{ID: "mgr", TargetType: acl.TargetIdentity, Target: id, InheritToChildren: true, Allow: []acl.Permission{acl.PermWriteACL}}},
	}); err != nil {
		t.Fatalf("Put ACL: %v", err)
	}
	path := "/api/v1/channels/" + e.secret.ID
	e.want(t, "edit inside own subtree", "PATCH", path, header, `{"description":"d"}`, 200)
	e.want(t, "move outside own subtree", "PATCH", path, header, `{"parent_id":"root"}`, 403)
	e.want(t, "create outside own subtree", "POST", "/api/v1/channels", header, `{"name":"X"}`, 403)
}

func TestAdminChannelCreateAndDelete(t *testing.T) {
	e := newAccessEnv(t, auth.AuthModeOptional)
	e.want(t, "anonymous admin create", "POST", "/api/v1/admin/channels", "", `{"name":"X"}`, 401)
	e.want(t, "anonymous admin delete", "DELETE", "/api/v1/admin/channels/"+e.secret.ID, "", "", 401)
	admin := "Bearer bootstrap-secret"
	rec := e.want(t, "admin create", "POST", "/api/v1/admin/channels", admin, `{"name":"X"}`, 201)
	var ch channel.Channel
	if err := json.Unmarshal(rec.Body.Bytes(), &ch); err != nil {
		t.Fatal(err)
	}
	e.want(t, "admin delete", "DELETE", "/api/v1/admin/channels/"+ch.ID, admin, "", 204)
}

func TestChannelContentRequiresAccess(t *testing.T) {
	for _, mode := range allAuthModes {
		t.Run(string(mode), func(t *testing.T) {
			e := newAccessEnv(t, mode)
			inside := mintBearerForTest(t, e.minter, "alice", e.secret.RoomName())
			outside := mintBearerForTest(t, e.minter, "bob", e.open.RoomName())
			// Reusing a member's name without the channel password gains nothing.
			sameName := mintBearerForTest(t, e.minter, "alice", e.open.RoomName())
			base := "/api/v1/channels/" + e.secret.ID

			rec := e.want(t, "member send", "POST", base+"/messages", inside, msgBody(1, "private text"), 201)
			var sent messageMutationResponse
			if err := json.Unmarshal(rec.Body.Bytes(), &sent); err != nil {
				t.Fatal(err)
			}
			e.want(t, "member read", "GET", base+"/messages", inside, "", 200)

			cursor := `{"last_read_message_id":"` + sent.Message.ID + `"}`
			for _, c := range []struct {
				who, header string
				code        int
			}{{"anonymous", "", 401}, {"other channel", outside, 403}, {"same name", sameName, 403}} {
				for _, r := range []struct{ method, path, body string }{
					{"GET", "/messages", ""},
					{"POST", "/messages", msgBody(2, "x")},
					{"POST", "/messages/tree", msgBody(3, "x")},
					{"GET", "/read-cursor", ""},
					{"PUT", "/read-cursor", cursor},
					{"GET", "/read-cursors", ""},
					{"POST", "/typing", "{}"},
				} {
					got := e.want(t, c.who+" "+r.method+r.path, r.method, base+r.path, c.header, r.body, c.code)
					if strings.Contains(got.Body.String(), "private text") {
						t.Fatalf("%s %s leaked a message", c.who, r.path)
					}
				}
			}
		})
	}
}

func TestChannelContentHonorsACL(t *testing.T) {
	e := newAccessEnv(t, auth.AuthModeOptional)
	bob := mintBearerForTest(t, e.minter, "bob", e.open.RoomName())
	base := "/api/v1/channels/" + e.open.ID
	put := func(version int64, deny acl.Permission) {
		t.Helper()
		if _, err := e.acl.Put(context.Background(), acl.PutInput{
			ChannelID: e.open.ID, InheritParentACL: true,
			Rules:           []acl.Rule{{ID: "deny", TargetType: acl.TargetIdentity, Target: "bob", Deny: []acl.Permission{deny}}},
			ExpectedVersion: version,
		}); err != nil {
			t.Fatalf("Put ACL: %v", err)
		}
	}
	put(0, acl.PermTextMessage)
	e.want(t, "muted read", "GET", base+"/messages", bob, "", 200)
	e.want(t, "muted send", "POST", base+"/messages", bob, msgBody(1, "x"), 403)
	put(1, acl.PermEnter)
	e.want(t, "denied read", "GET", base+"/messages", bob, "", 403)
}

func TestTreeBroadcastSkipsInaccessibleChannels(t *testing.T) {
	e := newAccessEnv(t, auth.AuthModeOptional)
	bob := mintBearerForTest(t, e.minter, "bob", e.open.RoomName())
	rec := e.want(t, "broadcast", "POST", "/api/v1/channels/"+e.open.ID+"/messages/tree", bob, msgBody(1, "hi"), 201)
	var res treeBroadcastResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &res); err != nil {
		t.Fatal(err)
	}
	if len(res.ChannelIDs) != 1 || res.ChannelIDs[0] != e.open.ID {
		t.Fatalf("broadcast reached inaccessible channels: %v", res.ChannelIDs)
	}
}

func TestEventStreamFiltersChannelContent(t *testing.T) {
	for _, mode := range allAuthModes {
		t.Run(string(mode), func(t *testing.T) {
			e := newAccessEnv(t, mode)
			ts := httptest.NewServer(e.h)
			defer ts.Close()
			inside := mintBearerForTest(t, e.minter, "alice", e.secret.RoomName())
			outside := mintBearerForTest(t, e.minter, "bob", e.open.RoomName())
			base := "/api/v1/channels/" + e.secret.ID

			// Event 1 gives every replaying subscriber a starting point.
			desc := "marker"
			if _, err := e.store.Update(e.open.ID, channel.UpdateRequest{Description: &desc}); err != nil {
				t.Fatal(err)
			}
			e.want(t, "replayed send", "POST", base+"/messages", inside, msgBody(1, "private text"), 201)

			ctx, cancel := context.WithTimeout(context.Background(), 10*time.Second)
			defer cancel()
			open := func(header string) <-chan parsedSSEFrame {
				frames, comments, _, resp := startSSEReaderWithAuth(ctx, t, ts.URL+"/api/v1/events", "1", header)
				t.Cleanup(func() { _ = resp.Body.Close() })
				waitForSSEComment(t, comments, ": connected")
				return frames
			}
			member, anonymous, other := open(inside), open(""), open(outside)

			e.want(t, "typing", "POST", base+"/typing", inside, "{}", 200)
			e.want(t, "live send", "POST", base+"/messages", inside, msgBody(2, "private text"), 201)
			end := "end"
			if _, err := e.store.Update(e.open.ID, channel.UpdateRequest{Description: &end}); err != nil {
				t.Fatal(err)
			}

			isEnd := func(f parsedSSEFrame) bool { return f.event == PublicEventChannelUpdated }
			for name, frames := range map[string]<-chan parsedSSEFrame{"anonymous": anonymous, "other channel": other} {
				waitForSSEFrame(t, frames, func(f parsedSSEFrame) bool {
					switch f.event {
					case PublicEventMessageCreated, PublicEventReadCursorUpdated, PublicEventTypingUpdated:
						t.Errorf("%s subscriber received %s: %s", name, f.event, f.data)
					}
					return isEnd(f)
				}, name+" end marker")
			}
			messages := 0
			waitForSSEFrame(t, member, func(f parsedSSEFrame) bool {
				if f.event == PublicEventMessageCreated {
					messages++
				}
				return isEnd(f)
			}, "member end marker")
			if messages != 2 {
				t.Fatalf("member received %d messages, want replayed + live", messages)
			}
		})
	}
}

func TestGuestCannotUseAccountIdentityOrDirectMessages(t *testing.T) {
	e := newAccessEnv(t, auth.AuthModeOptional)
	aliceID, aliceSession := e.account(t)
	bobID, _ := e.account(t)
	tokenPath := "/api/v1/channels/" + e.open.ID + "/token"

	for _, id := range []string{aliceID, strings.ToUpper(aliceID), "usr_unknown"} {
		for _, path := range []string{tokenPath, tokenPath + "/refresh"} {
			rec := e.want(t, "claim "+id, "POST", path, "", `{"identity":"`+id+`"}`, 403)
			if !strings.Contains(rec.Body.String(), "identity_reserved") {
				t.Fatalf("unexpected error: %s", rec.Body.String())
			}
		}
	}
	e.want(t, "signed-in token", "POST", tokenPath, aliceSession, `{"identity":"ignored"}`, 200)

	alice := mintBearerForTest(t, e.minter, aliceID, e.open.RoomName())
	bob := mintBearerForTest(t, e.minter, bobID, e.open.RoomName())
	guest := mintBearerForTest(t, e.minter, "carol", e.open.RoomName())
	e.want(t, "account DM", "POST", "/api/v1/direct-messages/"+bobID, alice, msgBody(1, "hello"), 201)
	e.want(t, "account DM read", "GET", "/api/v1/direct-messages/"+aliceID, bob, "", 200)
	for _, r := range []struct{ method, path, body string }{
		{"GET", "", ""},
		{"GET", "/" + aliceID, ""},
		{"POST", "/" + aliceID, msgBody(2, "x")},
		{"GET", "/" + aliceID + "/read-cursor", ""},
		{"PUT", "/" + aliceID + "/read-cursor", `{"last_read_message_id":"x"}`},
		{"POST", "/" + aliceID + "/typing", "{}"},
		{"PATCH", "/" + aliceID + "/messages/x", `{"body":"x"}`},
		{"DELETE", "/" + aliceID + "/messages/x", ""},
	} {
		rec := e.want(t, "guest "+r.method+r.path, r.method, "/api/v1/direct-messages"+r.path, guest, r.body, 403)
		if !strings.Contains(rec.Body.String(), "account_required") {
			t.Fatalf("unexpected error: %s", rec.Body.String())
		}
	}
}

func TestLoopbackTokenCannotReadContent(t *testing.T) {
	e := newAccessEnv(t, auth.AuthModeRequired)
	token := mintBearerForTest(t, e.minter, "alice", livekit.LoopbackRoomPrefix+"abc")
	for _, path := range []string{"/api/v1/channels/" + e.open.ID + "/messages", "/api/v1/direct-messages", "/api/v1/events"} {
		e.want(t, path, "GET", path, token, "", 403)
	}
}

func TestMessageEditDeleteRequiresChannelAccess(t *testing.T) {
	e := newAccessEnv(t, auth.AuthModeOptional)
	path := "/api/v1/channels/" + e.secret.ID + "/messages"
	member := mintBearerForTest(t, e.minter, "alice", e.secret.RoomName())
	outsider := mintBearerForTest(t, e.minter, "alice", e.open.RoomName())
	rec := e.want(t, "send", "POST", path, member, msgBody(1, "hello"), 201)
	var sent messageMutationResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &sent); err != nil {
		t.Fatal(err)
	}
	msg := path + "/" + sent.Message.ID
	e.want(t, "outsider edit", "PATCH", msg, outsider, `{"body":"x"}`, 403)
	e.want(t, "outsider delete", "DELETE", msg, outsider, "", 403)
	e.want(t, "member edit", "PATCH", msg, member, `{"body":"edited"}`, 200)
	e.want(t, "member delete", "DELETE", msg, member, "", 200)
}

func TestDirectMessageEditAndDeleteEventsReachParticipants(t *testing.T) {
	s := &Server{}
	for _, evType := range []string{PublicEventDirectMessageCreated, PublicEventDirectMessageUpdated, PublicEventDirectMessageDeleted} {
		if !s.canReceivePublicEvent(context.Background(), channelViewer{identity: "alice"}, PublicEvent{Type: evType}) {
			t.Fatalf("%s was dropped", evType)
		}
	}
}

func TestGuestDoesNotInheritNamedGrants(t *testing.T) {
	e := newAccessEnv(t, auth.AuthModeOptional)
	ctx := context.Background()
	if _, err := e.users.Create(ctx, users.CreateInput{Identity: "boss", Roles: []string{rbac.RoleOwner}}); err != nil {
		t.Fatal(err)
	}
	ownerID, ownerSession := e.account(t, rbac.RoleOwner)
	staff, err := e.store.Create(channel.CreateRequest{Name: "Staff"})
	if err != nil {
		t.Fatal(err)
	}
	private, err := e.store.Create(channel.CreateRequest{ParentID: staff.ID, Name: "Private"})
	if err != nil {
		t.Fatal(err)
	}
	for _, in := range []acl.PutInput{
		{ChannelID: staff.ID, InheritParentACL: true, Rules: []acl.Rule{
			{TargetType: acl.TargetEveryone, InheritToChildren: true, Deny: []acl.Permission{acl.PermEnter}},
		}},
		{ChannelID: private.ID, InheritParentACL: true, Rules: []acl.Rule{
			{TargetType: acl.TargetIdentity, Target: "boss", Allow: []acl.Permission{acl.PermEnter}},
			{TargetType: acl.TargetIdentity, Target: ownerID, Allow: []acl.Permission{acl.PermEnter}},
		}},
	} {
		if _, err := e.acl.Put(ctx, in); err != nil {
			t.Fatal(err)
		}
	}
	if _, err := e.acl.Put(ctx, acl.PutInput{ChannelID: e.open.ID, InheritParentACL: true, Rules: []acl.Rule{
		{TargetType: acl.TargetIdentity, Target: "muted", Deny: []acl.Permission{acl.PermTextMessage}},
	}}); err != nil {
		t.Fatal(err)
	}

	e.want(t, "guest named in private ACL", "POST", "/api/v1/channels/"+private.ID+"/token", "", `{"identity":"boss"}`, 403)
	e.want(t, "account named in private ACL", "POST", "/api/v1/channels/"+private.ID+"/token", ownerSession, `{}`, 200)

	messages := "/api/v1/channels/" + e.open.ID + "/messages"
	author := mintBearerForTest(t, e.minter, "alice", e.open.RoomName())
	rec := e.want(t, "send", "POST", messages, author, msgBody(1, "hello"), 201)
	var sent messageMutationResponse
	if err := json.Unmarshal(rec.Body.Bytes(), &sent); err != nil {
		t.Fatal(err)
	}
	boss := mintBearerForTest(t, e.minter, "boss", e.open.RoomName())
	owner := mintBearerForTest(t, e.minter, ownerID, e.open.RoomName())
	e.want(t, "guest moderator delete", "DELETE", messages+"/"+sent.Message.ID, boss, "", 403)
	move := "/api/v1/channels/" + e.open.ID + "/participants/alice/move"
	rec = e.want(t, "guest move", "POST", move, boss, `{"target_channel_id":"root"}`, 403)
	if !strings.Contains(rec.Body.String(), "move_permission_denied") {
		t.Fatalf("unexpected error: %s", rec.Body.String())
	}
	e.want(t, "account moderator delete", "DELETE", messages+"/"+sent.Message.ID, owner, "", 200)

	// Restrictions on a guest name still apply.
	muted := mintBearerForTest(t, e.minter, "muted", e.open.RoomName())
	e.want(t, "restricted guest", "POST", messages, muted, msgBody(2, "x"), 403)
}
