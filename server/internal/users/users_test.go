package users

import (
	"context"
	"errors"
	"path/filepath"
	"testing"

	"github.com/mumbo-org/mumbo/server/internal/rbac"
)

func TestLocalStoreCRUDAndPersistence(t *testing.T) {
	ctx := context.Background()
	path := filepath.Join(t.TempDir(), "users.json")
	store, err := NewFileStore(path)
	if err != nil {
		t.Fatalf("new file store: %v", err)
	}

	alice, err := store.Create(ctx, CreateInput{
		Identity:    "alice",
		DisplayName: "Alice",
		Roles:       []string{rbac.RoleModerator},
	})
	if err != nil {
		t.Fatalf("create alice: %v", err)
	}
	if alice.Status != StatusActive || alice.Version != 1 {
		t.Fatalf("unexpected alice: %+v", alice)
	}

	// Duplicate identity (case-insensitive) is rejected.
	if _, err := store.Create(ctx, CreateInput{Identity: "ALICE"}); !errors.Is(err, ErrAlreadyExists) {
		t.Fatalf("expected ErrAlreadyExists, got %v", err)
	}

	// Search & filter.
	res, err := store.List(ctx, ListQuery{Search: "ali", Role: rbac.RoleModerator, Status: StatusActive})
	if err != nil || res.Total != 1 || len(res.Users) != 1 {
		t.Fatalf("unexpected list result: %+v err=%v", res, err)
	}

	// Stale version conflict.
	newName := "Alice Renamed"
	if _, err := store.Update(ctx, alice.ID, UpdateInput{DisplayName: &newName, ExpectedVersion: 42}); !errors.Is(err, ErrConflict) {
		t.Fatalf("expected ErrConflict, got %v", err)
	}

	// Rename + deactivate.
	deactivated := StatusDeactivated
	updated, err := store.Update(ctx, alice.ID, UpdateInput{
		DisplayName:     &newName,
		Status:          &deactivated,
		ExpectedVersion: alice.Version,
	})
	if err != nil || updated.Version != 2 || updated.Status != StatusDeactivated || updated.DisplayName != "Alice Renamed" {
		t.Fatalf("unexpected updated user: %+v err=%v", updated, err)
	}

	// Reload from disk and verify persistence.
	reloaded, err := NewFileStore(path)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	got, err := reloaded.GetByIdentity(ctx, "ALICE")
	if err != nil || got.ID != alice.ID || got.Status != StatusDeactivated {
		t.Fatalf("reloaded user mismatch: %+v err=%v", got, err)
	}

	// Delete with conflict check then succeed.
	if _, err := reloaded.Delete(ctx, alice.ID, 1); !errors.Is(err, ErrConflict) {
		t.Fatalf("expected ErrConflict on delete, got %v", err)
	}
	deleted, err := reloaded.Delete(ctx, alice.ID, updated.Version)
	if err != nil || deleted.ID != alice.ID {
		t.Fatalf("delete failed: %+v err=%v", deleted, err)
	}
	if _, err := reloaded.Get(ctx, alice.ID); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound after delete, got %v", err)
	}
}
