package api

import (
	"bytes"
	"context"
	"encoding/json"
	"log/slog"
	"net/http"
	"net/http/httptest"
	"net/url"
	"strings"
	"sync"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/audit"
	"github.com/mumbo-org/mumbo/server/internal/auth"
	"github.com/mumbo-org/mumbo/server/internal/channel"
	"github.com/mumbo-org/mumbo/server/internal/config"
	"github.com/mumbo-org/mumbo/server/internal/events"
	"github.com/mumbo-org/mumbo/server/internal/livekit"
	"github.com/mumbo-org/mumbo/server/internal/policy"
	"github.com/mumbo-org/mumbo/server/internal/users"
)

type inviteEnv struct {
	t        *testing.T
	handler  http.Handler
	accounts *auth.Service // open registration, on the same store as handler
	invites  *auth.Service // the invite-only service that handler uses
	channels *channel.Store
	acls     acl.Store
	users    users.Store
	policy   policy.Store
	audit    audit.Store
	log      *events.Log
	logs     *bytes.Buffer
	now      time.Time
}

func newInviteEnv(t *testing.T) *inviteEnv {
	t.Helper()
	minter, err := livekit.NewMinter("devkey", "secret-test-key", 0)
	if err != nil {
		t.Fatal(err)
	}
	e := &inviteEnv{
		t: t, channels: channel.NewStore(), acls: acl.NewMemoryStore(), users: users.NewMemoryStore(),
		policy: policy.NewMemoryStore(), audit: audit.NewMemoryStore(), log: events.NewLog(64), logs: &bytes.Buffer{},
		now: time.Now(),
	}
	store := auth.NewMemoryStore()
	service := func(mode auth.AuthMode) *auth.Service {
		svc, err := auth.NewService(auth.Options{Store: store, Mode: mode, AllowLocalAccounts: true, Clock: func() time.Time { return e.now }})
		if err != nil {
			t.Fatal(err)
		}
		return svc
	}
	e.accounts, e.invites = service(auth.AuthModeOptional), service(auth.AuthModeInviteOnly)
	e.handler = NewHandlerWithOptions(config.Config{}, e.channels, minter, minter, slog.New(slog.NewTextHandler(e.logs, nil)),
		WithAuthService(e.invites), WithEventLog(e.log), WithACLStore(e.acls), WithUserStore(e.users),
		WithPolicyStore(e.policy), WithAuditStore(e.audit))
	return e
}

func (e *inviteEnv) channel(name string) string {
	e.t.Helper()
	ch, err := e.channels.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: name})
	if err != nil {
		e.t.Fatal(err)
	}
	return ch.ID
}

// account registers a local account and returns its ID and access token.
func (e *inviteEnv) account(name string) (id, token string) {
	e.t.Helper()
	res, err := e.accounts.CreateSession(context.Background(), auth.SessionRequest{
		Mode: auth.SessionModeLocalRegister, Username: name, Password: "long-enough-password",
	})
	if err != nil {
		e.t.Fatal(err)
	}
	return res.User.ID, res.AccessToken
}

func (e *inviteEnv) do(status int, method, path, token, body string) []byte {
	e.t.Helper()
	req := httptest.NewRequest(method, path, strings.NewReader(body))
	req.Host = "voice.example.com"
	req.Header.Set("X-Forwarded-Proto", "https")
	if token != "" {
		req.Header.Set("Authorization", "Bearer "+token)
	}
	w := httptest.NewRecorder()
	e.handler.ServeHTTP(w, req)
	if w.Code != status {
		e.t.Fatalf("%s %s: got %d, want %d: %s", method, path, w.Code, status, w.Body)
	}
	return w.Body.Bytes()
}

func (e *inviteEnv) create(channelID, token, body string) createChannelInviteResponse {
	e.t.Helper()
	var out createChannelInviteResponse
	if err := json.Unmarshal(e.do(http.StatusCreated, http.MethodPost, "/api/v1/channels/"+channelID+"/invites", token, body), &out); err != nil {
		e.t.Fatal(err)
	}
	return out
}

func (e *inviteEnv) list(channelID, token string) []auth.PublicInvite {
	e.t.Helper()
	var out channelInviteListResponse
	if err := json.Unmarshal(e.do(http.StatusOK, http.MethodGet, "/api/v1/channels/"+channelID+"/invites", token, ""), &out); err != nil {
		e.t.Fatal(err)
	}
	return out.Invites
}

func (e *inviteEnv) join(status int, code string) {
	e.t.Helper()
	e.do(status, http.MethodPost, "/api/v1/auth/session", "", `{"mode":"invite","invite_code":"`+code+`","display_name":"New"}`)
}

func TestMemberInviteJoinsInviteOnlyServer(t *testing.T) {
	e := newInviteEnv(t)
	ch := e.channel("Lobby")
	id, token := e.account("alice")

	inv := e.create(ch, token, "")
	ttl := time.Until(*inv.Invite.ExpiresAt)
	if inv.Invite.MaxUses != 10 || ttl < 24*time.Hour-time.Minute || ttl > 24*time.Hour ||
		inv.Invite.ChannelID != ch || inv.Invite.CreatedBy != id {
		t.Fatalf("invite: %+v", inv.Invite)
	}
	if want := "https://voice.example.com/join?channel=" + url.QueryEscape(ch) + "&invite=" + inv.Code; inv.Link != want {
		t.Fatalf("link: got %q, want %q", inv.Link, want)
	}
	e.do(http.StatusForbidden, http.MethodPost, "/api/v1/auth/session", "", `{"mode":"guest"}`)
	e.join(http.StatusCreated, inv.Code)

	custom := e.create(ch, token, `{"expires_in_seconds":604800,"max_uses":1}`)
	e.join(http.StatusCreated, custom.Code)
	e.join(http.StatusForbidden, custom.Code)
	for _, body := range []string{
		`{"expires_in_seconds":59}`, `{"expires_in_seconds":604801}`, `{"expires_in_seconds":9223372036854775807}`,
		`{"max_uses":0}`, `{"max_uses":101}`, `{"label":"x"}`,
	} {
		e.do(http.StatusBadRequest, http.MethodPost, "/api/v1/channels/"+ch+"/invites", token, body)
	}
	e.do(http.StatusNotFound, http.MethodPost, "/api/v1/channels/missing/invites", token, "")

	e.now = e.now.Add(25 * time.Hour)
	e.join(http.StatusForbidden, inv.Code)
}

func TestInviteCreationIsRestricted(t *testing.T) {
	e := newInviteEnv(t)
	ctx := context.Background()
	ch := e.channel("Lobby")
	path := "/api/v1/channels/" + ch + "/invites"
	session := func(req auth.SessionRequest) auth.SessionResult {
		t.Helper()
		res, err := e.accounts.CreateSession(ctx, req)
		if err != nil {
			t.Fatal(err)
		}
		return res
	}
	addUser := func(id string, roles ...string) {
		t.Helper()
		if _, err := e.users.Create(ctx, users.CreateInput{ID: id, Identity: id, DisplayName: id, Roles: roles}); err != nil {
			t.Fatal(err)
		}
	}

	e.do(http.StatusUnauthorized, http.MethodPost, path, "", "")
	e.do(http.StatusUnauthorized, http.MethodPost, path, "not-a-session", "")

	// A guest is refused even with a member entry in the user directory.
	guest := session(auth.SessionRequest{Mode: auth.SessionModeGuest})
	addUser(guest.User.ID, "member")
	e.do(http.StatusForbidden, http.MethodPost, path, guest.AccessToken, "")
	e.do(http.StatusForbidden, http.MethodGet, path, guest.AccessToken, "")
	e.do(http.StatusForbidden, http.MethodDelete, "/api/v1/invites/inv_x", guest.AccessToken, "")

	// Someone who joined with an invite needs a role from an administrator.
	aliceID, alice := e.account("alice")
	invited := session(auth.SessionRequest{Mode: auth.SessionModeInvite, InviteCode: e.create(ch, alice, "").Code})
	e.do(http.StatusForbidden, http.MethodPost, path, invited.AccessToken, "")
	addUser(invited.User.ID, "member")
	e.create(ch, invited.AccessToken, "")

	// Directory roles win over the member default.
	lowID, low := e.account("low-role")
	addUser(lowID, "guest")
	e.do(http.StatusForbidden, http.MethodPost, path, low, "")

	bannedID, banned := e.account("banned")
	if _, err := e.policy.CreateBan(ctx, policy.CreateBanInput{Identity: bannedID}); err != nil {
		t.Fatal(err)
	}
	e.do(http.StatusForbidden, http.MethodPost, path, banned, "")

	for _, perm := range []acl.Permission{acl.PermCreateInvite, acl.PermEnter} {
		denied := e.channel("Denied " + string(perm))
		if _, err := e.acls.Put(ctx, acl.PutInput{ChannelID: denied, InheritParentACL: true, Rules: []acl.Rule{
			{TargetType: acl.TargetIdentity, Target: aliceID, Deny: []acl.Permission{perm}},
		}}); err != nil {
			t.Fatal(err)
		}
		e.do(http.StatusForbidden, http.MethodPost, "/api/v1/channels/"+denied+"/invites", alice, "")
	}
}

func TestMembersManageOnlyTheirOwnInvites(t *testing.T) {
	e := newInviteEnv(t)
	ch, other := e.channel("Lobby"), e.channel("Other")
	_, alice := e.account("alice")
	_, bob := e.account("bob")
	inv := e.create(ch, alice, "")
	e.create(other, alice, "")
	admin, err := e.invites.CreateInvite(context.Background(), auth.CreateInviteInput{CreatedBy: "ops"})
	if err != nil {
		t.Fatal(err)
	}

	if got := e.list(ch, alice); len(got) != 1 || got[0].ID != inv.Invite.ID || !got[0].Active {
		t.Fatalf("own invites: %+v", got)
	}
	if got := e.list(ch, bob); got == nil || len(got) != 0 {
		t.Fatalf("other member's list: %+v", got)
	}
	e.do(http.StatusNotFound, http.MethodDelete, "/api/v1/invites/"+inv.Invite.ID, bob, "")
	e.do(http.StatusNotFound, http.MethodDelete, "/api/v1/invites/"+admin.Invite.ID, alice, "")
	e.do(http.StatusNoContent, http.MethodDelete, "/api/v1/invites/"+inv.Invite.ID, alice, "")
	if got := e.list(ch, alice); len(got) != 0 {
		t.Fatalf("after revoking: %+v", got)
	}
	e.join(http.StatusForbidden, inv.Code)
	e.join(http.StatusCreated, admin.Code)

	// Administrators see member invites with their channel and creator.
	all, err := e.invites.ListInvites(context.Background(), true)
	if err != nil || len(all) != 3 {
		t.Fatalf("admin list: %+v err=%v", all, err)
	}
}

func TestDeletingChannelRevokesInvites(t *testing.T) {
	e := newInviteEnv(t)
	_, token := e.account("alice")
	ch, other := e.channel("Lobby"), e.channel("Other")
	inv, kept := e.create(ch, token, ""), e.create(other, token, "")
	managerID, manager := e.account("manager")
	if _, err := e.users.Create(context.Background(), users.CreateInput{ID: managerID, Identity: managerID, DisplayName: "Manager", Roles: []string{"admin"}}); err != nil {
		t.Fatal(err)
	}
	e.do(http.StatusNoContent, http.MethodDelete, "/api/v1/channels/"+ch, manager, "")
	e.join(http.StatusForbidden, inv.Code)
	e.join(http.StatusCreated, kept.Code)

	// The temporary channel reaper and the MCP tool delete through the store.
	temp, err := e.channels.Create(channel.CreateRequest{ParentID: channel.RootChannelID, Name: "Temp", Temporary: true})
	if err != nil {
		t.Fatal(err)
	}
	inv = e.create(temp.ID, token, "")
	if _, err := e.channels.DeleteIfTemporaryLeaf(temp.ID); err != nil {
		t.Fatal(err)
	}
	e.join(http.StatusForbidden, inv.Code)
}

func TestInviteLastSlotIsUsedOnce(t *testing.T) {
	e := newInviteEnv(t)
	_, token := e.account("alice")
	inv := e.create(e.channel("Lobby"), token, `{"max_uses":1}`)
	var wg sync.WaitGroup
	errs := make([]error, 20)
	for i := range errs {
		wg.Add(1)
		go func() {
			defer wg.Done()
			_, errs[i] = e.invites.CreateSession(context.Background(), auth.SessionRequest{InviteCode: inv.Code})
		}()
	}
	wg.Wait()
	joined := 0
	for _, err := range errs {
		if err == nil {
			joined++
		}
	}
	if joined != 1 {
		t.Fatalf("%d users joined with a single-use invite", joined)
	}
}

func TestInviteCreationIsRateLimitedAndCodesStaySecret(t *testing.T) {
	e := newInviteEnv(t)
	ch := e.channel("Lobby")
	_, alice := e.account("alice")
	_, bob := e.account("bob")
	codes := []string{}
	for range inviteCreateLimit {
		codes = append(codes, e.create(ch, alice, "").Code)
	}
	e.do(http.StatusTooManyRequests, http.MethodPost, "/api/v1/channels/"+ch+"/invites", alice, "")
	codes = append(codes, e.create(ch, bob, "").Code)
	e.join(http.StatusCreated, codes[0])
	e.do(http.StatusNoContent, http.MethodDelete, "/api/v1/invites/"+e.list(ch, alice)[0].ID, alice, "")

	page, err := e.audit.Query(context.Background(), audit.Query{Limit: 100})
	if err != nil {
		t.Fatal(err)
	}
	dump, err := json.Marshal([]any{page, e.log.List("", 100), e.list(ch, alice)})
	if err != nil {
		t.Fatal(err)
	}
	if !bytes.Contains(dump, []byte("invite.create")) || !bytes.Contains(dump, []byte("invite.revoke")) {
		t.Fatalf("audit entries missing: %s", dump)
	}
	for _, code := range codes {
		if bytes.Contains(dump, []byte(code)) || bytes.Contains(dump, []byte(auth.HashOpaqueToken(code))) || strings.Contains(e.logs.String(), code) {
			t.Fatal("an invite code or its hash leaked")
		}
	}
}
