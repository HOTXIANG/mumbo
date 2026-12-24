package channel

import (
	"errors"
	"path/filepath"
	"testing"
)

func strPtr(v string) *string { return &v }
func intPtr(v int) *int       { return &v }

func TestStoreUpdateCycleRootAndPersistence(t *testing.T) {
	dataPath := filepath.Join(t.TempDir(), "channels.json")
	persist, err := NewJSONFilePersistence(dataPath)
	if err != nil {
		t.Fatalf("NewJSONFilePersistence: %v", err)
	}
	store, err := NewPersistentStore(persist)
	if err != nil {
		t.Fatalf("NewPersistentStore: %v", err)
	}

	// Create A -> B -> C hierarchy plus sibling D.
	chA, err := store.Create(CreateRequest{ParentID: RootChannelID, Name: "A", Position: 1})
	if err != nil {
		t.Fatalf("create A: %v", err)
	}
	chB, err := store.Create(CreateRequest{ParentID: chA.ID, Name: "B", Position: 1})
	if err != nil {
		t.Fatalf("create B: %v", err)
	}
	chC, err := store.Create(CreateRequest{ParentID: chB.ID, Name: "C", Position: 1})
	if err != nil {
		t.Fatalf("create C: %v", err)
	}
	chD, err := store.Create(CreateRequest{ParentID: RootChannelID, Name: "D", Position: 2})
	if err != nil {
		t.Fatalf("create D: %v", err)
	}

	// Root rename and reparent rejected.
	if _, err := store.Update(RootChannelID, UpdateRequest{Name: strPtr("Renamed Root")}); !errors.Is(err, ErrRootProtected) {
		t.Fatalf("expected ErrRootProtected on root rename, got %v", err)
	}
	if _, err := store.Update(RootChannelID, UpdateRequest{ParentID: strPtr(chA.ID)}); !errors.Is(err, ErrRootProtected) {
		t.Fatalf("expected ErrRootProtected on root reparent, got %v", err)
	}
	// Root description update is permitted.
	rootUpdated, err := store.Update(RootChannelID, UpdateRequest{Description: strPtr("Welcome")})
	if err != nil || rootUpdated.Description != "Welcome" {
		t.Fatalf("expected root description update to succeed, got %+v, %v", rootUpdated, err)
	}

	// Self-parent and descendant cycle rejected.
	if _, err := store.Update(chA.ID, UpdateRequest{ParentID: strPtr(chA.ID)}); !errors.Is(err, ErrCycleDetected) {
		t.Fatalf("expected ErrCycleDetected on self-parent, got %v", err)
	}
	if _, err := store.Update(chA.ID, UpdateRequest{ParentID: strPtr(chC.ID)}); !errors.Is(err, ErrCycleDetected) {
		t.Fatalf("expected ErrCycleDetected on descendant cycle, got %v", err)
	}

	// Duplicate sibling rejected.
	if _, err := store.Update(chD.ID, UpdateRequest{Name: strPtr("a")}); !errors.Is(err, ErrDuplicateName) {
		t.Fatalf("expected ErrDuplicateName, got %v", err)
	}

	// Missing parent / missing channel.
	if _, err := store.Update(chD.ID, UpdateRequest{ParentID: strPtr("does-not-exist")}); !errors.Is(err, ErrParentNotFound) {
		t.Fatalf("expected ErrParentNotFound, got %v", err)
	}
	if _, err := store.Update("missing", UpdateRequest{Name: strPtr("X")}); !errors.Is(err, ErrNotFound) {
		t.Fatalf("expected ErrNotFound, got %v", err)
	}

	// Invalid values rejected atomically without mutating state.
	if _, err := store.Update(chD.ID, UpdateRequest{Name: strPtr("Valid"), MaxUsers: intPtr(-1)}); !errors.Is(err, ErrInvalidInput) {
		t.Fatalf("expected ErrInvalidInput, got %v", err)
	}
	afterFail, _ := store.Get(chD.ID)
	if afterFail.Name != "D" {
		t.Fatalf("expected atomic rollback on invalid field, got name %q", afterFail.Name)
	}

	// Valid partial update persists across reload.
	updated, err := store.Update(chD.ID, UpdateRequest{
		Name:     strPtr("Lobby"),
		ParentID: strPtr(chA.ID),
		MaxUsers: intPtr(8),
		Position: intPtr(5),
	})
	if err != nil {
		t.Fatalf("Update chD: %v", err)
	}
	if updated.Name != "Lobby" || updated.ParentID == nil || *updated.ParentID != chA.ID || updated.MaxUsers != 8 || updated.Position != 5 {
		t.Fatalf("unexpected updated channel: %+v", updated)
	}

	reloaded, err := NewPersistentStore(persist)
	if err != nil {
		t.Fatalf("reload store: %v", err)
	}
	got, err := reloaded.Get(chD.ID)
	if err != nil {
		t.Fatalf("reloaded Get: %v", err)
	}
	if got.Name != "Lobby" || got.ParentID == nil || *got.ParentID != chA.ID || got.MaxUsers != 8 || got.Position != 5 {
		t.Fatalf("persisted update mismatch after reload: %+v", got)
	}
}
