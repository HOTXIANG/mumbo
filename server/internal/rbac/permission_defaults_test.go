package rbac

import (
	"context"
	"os"
	"path/filepath"
	"slices"
	"testing"

	"github.com/mumbo-org/mumbo/server/internal/acl"
)

func TestFileStoreAddsNewDefaultPermissionsOnce(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "rbac.json")
	// A snapshot written before create_invite existed. The admin role denies it.
	if err := os.WriteFile(path, []byte(`{"schema_version":1,"roles":[
		{"id":"moderator","name":"Moderator","rank":60,"allow":["enter","move"],"version":3},
		{"id":"admin","name":"Admin","rank":80,"allow":["enter"],"deny":["create_invite"],"version":1},
		{"id":"member","name":"Member","rank":40,"allow":["enter"],"version":1},
		{"id":"helper","name":"Helper","rank":50,"allow":["move"],"version":1}
	]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	has := func(s *LocalStore, id string) bool {
		t.Helper()
		role, err := s.GetRole(ctx, id)
		if err != nil {
			t.Fatal(err)
		}
		return slices.Contains(role.Allow, acl.PermCreateInvite)
	}

	store, err := NewFileStore(path)
	if err != nil {
		t.Fatal(err)
	}
	for id, want := range map[string]bool{"owner": true, "moderator": true, "admin": false, "member": true, "helper": false} {
		if has(store, id) != want {
			t.Errorf("role %s: create_invite allowed = %v, want %v", id, !want, want)
		}
	}

	// An admin's later removal survives a restart.
	allow := []acl.Permission{acl.PermEnter}
	if _, err := store.UpdateRole(ctx, RoleModerator, UpdateRoleInput{Allow: &allow}); err != nil {
		t.Fatal(err)
	}
	if store, err = NewFileStore(path); err != nil {
		t.Fatal(err)
	}
	if has(store, RoleModerator) {
		t.Error("create_invite was granted again after an admin removed it")
	}
}

// A server that ran a version with create_invite but without the
// manage_messages upgrade receives only manage_messages.
func TestFileStoreAddsManageMessagesOnUpgrade(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "rbac.json")
	if err := os.WriteFile(path, []byte(`{"schema_version":1,"permission_defaults":1,"roles":[
		{"id":"owner","name":"Owner","rank":100,"allow":["enter"],"version":1},
		{"id":"admin","name":"Admin","rank":80,"allow":["enter"],"deny":["manage_messages"],"version":1},
		{"id":"moderator","name":"Moderator","rank":60,"allow":["enter"],"version":1},
		{"id":"member","name":"Member","rank":40,"allow":["enter"],"version":1},
		{"id":"helper","name":"Helper","rank":50,"allow":["enter"],"version":1}
	]}`), 0o600); err != nil {
		t.Fatal(err)
	}
	store, err := NewFileStore(path)
	if err != nil {
		t.Fatal(err)
	}
	check := func(want map[string]bool) {
		t.Helper()
		for id, allowed := range want {
			role, err := store.GetRole(ctx, id)
			if err != nil {
				t.Fatal(err)
			}
			if got := slices.Contains(role.Allow, acl.PermManageMessages); got != allowed {
				t.Errorf("role %s: manage_messages allowed = %v, want %v", id, got, allowed)
			}
			if slices.Contains(role.Allow, acl.PermCreateInvite) {
				t.Errorf("role %s: create_invite was granted a second time", id)
			}
		}
	}
	check(map[string]bool{"owner": true, "admin": false, "moderator": true, "member": false, "helper": false})

	// An admin's later removal survives a restart, and the other roles keep it.
	allow := []acl.Permission{acl.PermEnter}
	if _, err := store.UpdateRole(ctx, RoleModerator, UpdateRoleInput{Allow: &allow}); err != nil {
		t.Fatal(err)
	}
	if store, err = NewFileStore(path); err != nil {
		t.Fatal(err)
	}
	check(map[string]bool{"owner": true, "moderator": false})
}
