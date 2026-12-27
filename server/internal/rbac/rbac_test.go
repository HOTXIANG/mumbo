package rbac

import (
	"context"
	"errors"
	"path/filepath"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/acl"
	"github.com/mumbo-org/mumbo/server/internal/channel"
)

func TestEvaluateHierarchyAndOverrides(t *testing.T) {
	now := time.Date(2026, 12, 24, 12, 0, 0, 0, time.UTC)
	store := NewMemoryStore(WithClock(func() time.Time { return now }))
	ctx := context.Background()

	// Create a custom "vip" role (rank 50) that allows screen_share + camera,
	// and a custom "muted-guest" role (rank 15) that denies speak.
	if _, err := store.CreateRole(ctx, CreateRoleInput{
		ID:    "vip",
		Name:  "VIP",
		Rank:  50,
		Allow: []acl.Permission{acl.PermScreenShare, acl.PermCamera},
	}); err != nil {
		t.Fatalf("create vip role: %v", err)
	}
	if _, err := store.CreateRole(ctx, CreateRoleInput{
		ID:   "muted-guest",
		Name: "Muted Guest",
		Rank: 15,
		Deny: []acl.Permission{acl.PermSpeak},
	}); err != nil {
		t.Fatalf("create muted-guest role: %v", err)
	}

	rootID := "root"
	root := channel.Channel{ID: rootID, Name: "Root", AllowScreenShare: false, AllowVideo: false}
	child := channel.Channel{ID: "voice-1", ParentID: &rootID, Name: "Voice 1", AllowScreenShare: false, AllowVideo: false}
	path := []channel.Channel{root, child}

	// Override on root inherited to children: deny speak for member, allow speak for moderator.
	if _, err := store.PutChannelOverrides(ctx, PutChannelOverridesInput{
		ChannelID:     "root",
		InheritParent: true,
		Overrides: []ChannelRoleOverride{
			{RoleID: RoleMember, InheritToChildren: true, Deny: []acl.Permission{acl.PermSpeak}},
			{RoleID: RoleModerator, InheritToChildren: true, Allow: []acl.Permission{acl.PermSpeak}},
		},
	}); err != nil {
		t.Fatalf("put root overrides: %v", err)
	}

	roles, err := store.RolesMap(ctx)
	if err != nil {
		t.Fatalf("roles map: %v", err)
	}
	// Built-in owner, admin, and moderator grant move and manage_messages; member and guest must not.
	for _, allowedRole := range []string{RoleOwner, RoleAdmin, RoleModerator} {
		perms := Evaluate([]channel.Channel{root}, roles, nil, nil, Subject{Identity: "u-" + allowedRole, RoleIDs: []string{allowedRole}})
		if !perms.Move {
			t.Fatalf("expected built-in role %q to grant move permission, got %+v", allowedRole, perms)
		}
		if !perms.ManageMessages {
			t.Fatalf("expected built-in role %q to grant manage_messages permission, got %+v", allowedRole, perms)
		}
	}
	for _, deniedRole := range []string{RoleMember, RoleGuest} {
		perms := Evaluate([]channel.Channel{root}, roles, nil, nil, Subject{Identity: "u-" + deniedRole, RoleIDs: []string{deniedRole}})
		if perms.Move {
			t.Fatalf("expected built-in role %q NOT to grant move permission, got %+v", deniedRole, perms)
		}
		if perms.ManageMessages {
			t.Fatalf("expected built-in role %q NOT to grant manage_messages permission, got %+v", deniedRole, perms)
		}
	}
	overrides, err := store.ListChannelOverrides(ctx)
	if err != nil {
		t.Fatalf("list overrides: %v", err)
	}

	// Member alone: speak denied by inherited root override.
	memberPerms := Evaluate(path, roles, overrides, nil, Subject{Identity: "alice", RoleIDs: []string{RoleMember}})
	if memberPerms.Speak {
		t.Fatalf("expected member speak=false, got true")
	}

	// User with both member (40) and moderator (60): higher rank moderator wins -> speak=true.
	modPerms := Evaluate(path, roles, overrides, nil, Subject{Identity: "bob", RoleIDs: []string{RoleMember, RoleModerator}})
	if !modPerms.Speak {
		t.Fatalf("expected moderator+member speak=true, got false")
	}

	// VIP (50) + muted-guest (15): VIP grants camera & screen_share, muted-guest denies speak.
	vipPerms := Evaluate(path, roles, overrides, nil, Subject{Identity: "carol", RoleIDs: []string{"muted-guest", "vip"}})
	if !vipPerms.ScreenShare || !vipPerms.Camera {
		t.Fatalf("expected vip screen_share=true and camera=true, got %+v", vipPerms)
	}
	if vipPerms.Speak {
		t.Fatalf("expected muted-guest deny speak to apply, got speak=true")
	}

	// Owner anti-lockout: write_acl is always true even if channel ACL tries to deny everyone.
	aclMap := map[string]acl.ChannelACL{
		"voice-1": {
			ChannelID:        "voice-1",
			InheritParentACL: true,
			Rules: []acl.Rule{
				{ID: "r1", TargetType: acl.TargetEveryone, Deny: []acl.Permission{acl.PermWriteACL}},
			},
		},
	}
	ownerPerms := Evaluate(path, roles, overrides, aclMap, Subject{Identity: "boss", RoleIDs: []string{RoleOwner}})
	if !ownerPerms.WriteACL {
		t.Fatalf("expected owner write_acl=true (anti-lockout)")
	}
}

func TestFileStorePersistenceAndConcurrency(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "rbac.json")
	store, err := NewFileStore(path)
	if err != nil {
		t.Fatalf("new file store: %v", err)
	}

	roles, err := store.ListRoles(ctx)
	if err != nil || len(roles) != 5 {
		t.Fatalf("expected 5 built-in roles, got %d (err=%v)", len(roles), err)
	}

	// Cannot delete built-in role.
	if err := store.DeleteRole(ctx, RoleAdmin, 1); !errors.Is(err, ErrSystemRoleProtected) {
		t.Fatalf("expected ErrSystemRoleProtected, got %v", err)
	}

	// Create custom role, update with conflict check, then reload from disk.
	created, err := store.CreateRole(ctx, CreateRoleInput{
		ID:    "dj",
		Name:  "DJ",
		Rank:  45,
		Allow: []acl.Permission{acl.PermSpeak},
	})
	if err != nil {
		t.Fatalf("create role: %v", err)
	}

	newName := "Music DJ"
	if _, err := store.UpdateRole(ctx, "dj", UpdateRoleInput{Name: &newName, ExpectedVersion: 99}); !errors.Is(err, ErrConflict) {
		t.Fatalf("expected ErrConflict, got %v", err)
	}
	updated, err := store.UpdateRole(ctx, "dj", UpdateRoleInput{Name: &newName, ExpectedVersion: created.Version})
	if err != nil || updated.Version != 2 || updated.Name != "Music DJ" {
		t.Fatalf("unexpected updated role: %+v err=%v", updated, err)
	}

	if _, err := store.PutChannelOverrides(ctx, PutChannelOverridesInput{
		ChannelID:     "root",
		InheritParent: true,
		Overrides: []ChannelRoleOverride{
			{RoleID: "dj", InheritToChildren: true, Allow: []acl.Permission{acl.PermScreenShareAudio}},
		},
	}); err != nil {
		t.Fatalf("put overrides: %v", err)
	}

	reloaded, err := NewFileStore(path)
	if err != nil {
		t.Fatalf("reload file store: %v", err)
	}
	got, err := reloaded.GetRole(ctx, "dj")
	if err != nil || got.Name != "Music DJ" || got.Version != 2 {
		t.Fatalf("reloaded role mismatch: %+v err=%v", got, err)
	}
	ov, exists, err := reloaded.GetChannelOverrides(ctx, "root")
	if err != nil || !exists || len(ov.Overrides) != 1 {
		t.Fatalf("reloaded overrides mismatch: %+v exists=%v err=%v", ov, exists, err)
	}
}
