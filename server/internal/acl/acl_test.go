package acl

import (
	"context"
	"errors"
	"os"
	"path/filepath"
	"reflect"
	"slices"
	"testing"
	"time"

	"github.com/mumbo-org/mumbo/server/internal/channel"
)

func strPtr(s string) *string { return &s }

func testHierarchy() (root, child, grandchild channel.Channel) {
	root = channel.Channel{ID: "root", Name: "Root", AllowScreenShare: false, AllowVideo: false}
	child = channel.Channel{ID: "team", ParentID: strPtr("root"), Name: "Team", AllowScreenShare: true, AllowVideo: false}
	grandchild = channel.Channel{ID: "dev", ParentID: strPtr("team"), Name: "Dev", AllowScreenShare: true, AllowVideo: true}
	return root, child, grandchild
}

func TestEvaluateBackwardCompatibleDefaults(t *testing.T) {
	root, _, grandchild := testHierarchy()

	pRoot := Evaluate([]channel.Channel{root}, nil, Subject{Identity: "alice"})
	if !pRoot.Traverse || !pRoot.Enter || !pRoot.Speak || !pRoot.TextMessage {
		t.Fatalf("expected root defaults to allow traverse/enter/speak/text_message, got %+v", pRoot)
	}
	if pRoot.ScreenShare || pRoot.ScreenShareAudio || pRoot.Camera || pRoot.WriteACL || pRoot.Move || pRoot.ManageMessages {
		t.Fatalf("expected root defaults to disallow screen/camera/write_acl/move/manage_messages, got %+v", pRoot)
	}
	if !PermMove.Valid() {
		t.Fatal("expected PermMove to be valid")
	}
	if !slices.Contains(AllPermissions(), PermMove) {
		t.Fatalf("expected AllPermissions to contain %q, got %v", PermMove, AllPermissions())
	}
	if !PermManageMessages.Valid() {
		t.Fatal("expected PermManageMessages to be valid")
	}
	if !slices.Contains(AllPermissions(), PermManageMessages) {
		t.Fatalf("expected AllPermissions to contain %q, got %v", PermManageMessages, AllPermissions())
	}
	pRoot.Set(PermMove, true)
	if !pRoot.Get(PermMove) || !pRoot.Move {
		t.Fatalf("expected Set/Get for PermMove to update Move field, got %+v", pRoot)
	}
	pRoot.Set(PermManageMessages, true)
	if !pRoot.Get(PermManageMessages) || !pRoot.ManageMessages {
		t.Fatalf("expected Set/Get for PermManageMessages to update ManageMessages field, got %+v", pRoot)
	}
	if got := pRoot.PublishSources(); !reflect.DeepEqual(got, []string{"microphone"}) {
		t.Fatalf("expected root publish sources [microphone], got %v", got)
	}

	pGrand := Evaluate([]channel.Channel{root, grandchild}, nil, Subject{Identity: "alice"})
	if !pGrand.ScreenShare || !pGrand.ScreenShareAudio || !pGrand.Camera {
		t.Fatalf("expected grandchild defaults to honor allow_screen_share/allow_video, got %+v", pGrand)
	}
	wantSources := []string{"microphone", "screen_share", "screen_share_audio", "camera"}
	if got := pGrand.PublishSources(); !reflect.DeepEqual(got, wantSources) {
		t.Fatalf("publish sources mismatch: got %v, want %v", got, wantSources)
	}
}

func TestEvaluateInheritanceAndDenyPrecedence(t *testing.T) {
	root, child, grandchild := testHierarchy()
	acls := map[string]ChannelACL{
		root.ID: {
			ChannelID:        root.ID,
			InheritParentACL: true,
			Rules: []Rule{
				{
					ID:                "r1",
					TargetType:        TargetEveryone,
					InheritToChildren: true,
					Deny:              []Permission{PermSpeak, PermTextMessage},
				},
				{
					ID:                "r2",
					TargetType:        TargetEveryone,
					InheritToChildren: true,
					// Same level allow AFTER deny must NOT override deny.
					Allow: []Permission{PermSpeak},
				},
				{
					ID:                "r3",
					TargetType:        TargetEveryone,
					InheritToChildren: false,
					// Must NOT apply to child/grandchild.
					Deny: []Permission{PermEnter},
				},
			},
		},
		child.ID: {
			ChannelID:        child.ID,
			InheritParentACL: true,
			Rules: []Rule{
				{
					ID:                "c1",
					TargetType:        TargetIdentity,
					Target:            "alice",
					InheritToChildren: true,
					Allow:             []Permission{PermSpeak},
				},
			},
		},
	}

	// On root, r3 denies enter and deny beats allow for speak.
	rootBob := Evaluate([]channel.Channel{root}, acls, Subject{Identity: "bob"})
	if rootBob.Enter || rootBob.Speak || rootBob.TextMessage {
		t.Fatalf("expected bob denied enter/speak/text on root, got %+v", rootBob)
	}

	// On grandchild, bob inherits speak/text_message deny from root, NOT r3's enter deny.
	grandBob := Evaluate([]channel.Channel{root, child, grandchild}, acls, Subject{Identity: "bob"})
	if !grandBob.Enter {
		t.Fatalf("expected bob allowed enter on grandchild (r3 non-inherited), got %+v", grandBob)
	}
	if grandBob.Speak || grandBob.TextMessage {
		t.Fatalf("expected bob denied speak/text_message inherited from root, got %+v", grandBob)
	}

	// On grandchild, alice gets child's inherited explicit allow for speak (case-insensitive match), while text_message remains denied.
	grandAlice := Evaluate([]channel.Channel{root, child, grandchild}, acls, Subject{Identity: "ALICE"})
	if !grandAlice.Enter || !grandAlice.Speak || grandAlice.TextMessage {
		t.Fatalf("expected alice enter=true speak=true text=false on grandchild, got %+v", grandAlice)
	}
}

func TestEvaluateInheritParentFalseTruncatesAndAdminAntiLockout(t *testing.T) {
	root, child, grandchild := testHierarchy()
	acls := map[string]ChannelACL{
		root.ID: {
			ChannelID:        root.ID,
			InheritParentACL: true,
			Rules: []Rule{
				{
					ID:                "r-lock",
					TargetType:        TargetEveryone,
					InheritToChildren: true,
					Deny:              []Permission{PermEnter, PermSpeak, PermWriteACL},
				},
			},
		},
		child.ID: {
			ChannelID:        child.ID,
			InheritParentACL: false, // truncates root's deny rules
			Rules: []Rule{
				{
					ID:                "c-deny-admin",
					TargetType:        TargetRole,
					Target:            "admin",
					InheritToChildren: true,
					Deny:              []Permission{PermWriteACL},
				},
			},
		},
	}

	userPerms := Evaluate([]channel.Channel{root, child, grandchild}, acls, Subject{Identity: "bob"})
	if !userPerms.Enter || !userPerms.Speak {
		t.Fatalf("expected inherit_parent_acl=false on child to truncate root denies, got %+v", userPerms)
	}
	if userPerms.WriteACL {
		t.Fatalf("expected non-admin bob not to have write_acl, got %+v", userPerms)
	}

	// Server Admin MUST retain write_acl even when explicitly denied and truncated.
	adminPerms := Evaluate([]channel.Channel{root, child, grandchild}, acls, Subject{Identity: "ops", Roles: []string{"admin"}, IsAdmin: true})
	if !adminPerms.WriteACL {
		t.Fatalf("expected admin anti-lockout to retain write_acl=true, got %+v", adminPerms)
	}

	inherited := CollectInheritedRules([]channel.Channel{root, child, grandchild}, acls)
	if len(inherited) != 1 || inherited[0].SourceChannelID != child.ID {
		t.Fatalf("expected only child's rule to be inherited by grandchild, got %+v", inherited)
	}
	childInherited := CollectInheritedRules([]channel.Channel{root, child}, acls)
	if len(childInherited) != 0 {
		t.Fatalf("expected child with inherit_parent_acl=false to inherit 0 rules, got %+v", childInherited)
	}
}

func TestNormalizeAndValidateRulesRejectsInvalid(t *testing.T) {
	cases := []struct {
		name  string
		rules []Rule
	}{
		{
			name: "unknown allow permission",
			rules: []Rule{
				{TargetType: TargetEveryone, Allow: []Permission{"fly"}},
			},
		},
		{
			name: "unknown deny permission",
			rules: []Rule{
				{TargetType: TargetEveryone, Deny: []Permission{"whisper_all"}},
			},
		},
		{
			name: "invalid target type",
			rules: []Rule{
				{TargetType: TargetType("group"), Target: "mods"},
			},
		},
		{
			name: "everyone with target",
			rules: []Rule{
				{TargetType: TargetEveryone, Target: "alice"},
			},
		},
		{
			name: "role without target",
			rules: []Rule{
				{TargetType: TargetRole},
			},
		},
		{
			name: "duplicate rule id",
			rules: []Rule{
				{ID: "dup", TargetType: TargetEveryone},
				{ID: "dup", TargetType: TargetIdentity, Target: "alice"},
			},
		},
	}

	for _, tc := range cases {
		t.Run(tc.name, func(t *testing.T) {
			if _, err := NormalizeAndValidateRules(tc.rules); !errors.Is(err, ErrInvalidInput) {
				t.Fatalf("expected ErrInvalidInput for %s, got %v", tc.name, err)
			}
		})
	}
}

func TestFileStorePersistenceAndValidation(t *testing.T) {
	dir := t.TempDir()
	path := filepath.Join(dir, "acls.json")
	fixed := time.Date(2026, 12, 25, 1, 2, 3, 0, time.UTC)

	store, err := NewFileStore(path, WithClock(func() time.Time { return fixed }))
	if err != nil {
		t.Fatalf("NewFileStore: %v", err)
	}

	ctx := context.Background()
	saved, err := store.Put(ctx, PutInput{
		ChannelID:        "root",
		InheritParentACL: true,
		Rules: []Rule{
			{
				ID:                "r1",
				TargetType:        TargetIdentity,
				Target:            "alice",
				InheritToChildren: true,
				Deny:              []Permission{PermSpeak},
			},
		},
	})
	if err != nil {
		t.Fatalf("Put: %v", err)
	}
	if saved.Version != 1 || !saved.UpdatedAt.Equal(fixed) {
		t.Fatalf("unexpected saved metadata: %+v", saved)
	}

	info, err := os.Stat(path)
	if err != nil {
		t.Fatalf("stat %s: %v", path, err)
	}
	if info.Mode().Perm() != 0o600 {
		t.Fatalf("expected 0600 file permissions, got %o", info.Mode().Perm())
	}

	// Optimistic locking mismatch fails with ErrConflict.
	if _, err := store.Put(ctx, PutInput{
		ChannelID:        "root",
		InheritParentACL: true,
		Rules:            nil,
		ExpectedVersion:  99,
	}); !errors.Is(err, ErrConflict) {
		t.Fatalf("expected ErrConflict, got %v", err)
	}

	// Reload verifies durability.
	reloaded, err := NewFileStore(path)
	if err != nil {
		t.Fatalf("reload NewFileStore: %v", err)
	}
	got, ok, err := reloaded.Get(ctx, "root")
	if err != nil || !ok {
		t.Fatalf("Get after reload: ok=%v err=%v", ok, err)
	}
	if got.Version != 1 || len(got.Rules) != 1 || got.Rules[0].Target != "alice" {
		t.Fatalf("unexpected reloaded ACL: %+v", got)
	}

	// Unknown permission in persisted file fails fast on load.
	badPath := filepath.Join(dir, "bad.json")
	if err := os.WriteFile(badPath, []byte(`{"schema_version":1,"channels":[{"channel_id":"root","inherit_parent_acl":true,"rules":[{"target_type":"everyone","deny":["bogus_perm"]}]}]}`), 0o600); err != nil {
		t.Fatalf("write bad acl: %v", err)
	}
	if _, err := NewFileStore(badPath); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput loading bad acl file, got %v", err)
	}
}
